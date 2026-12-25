import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `setup-api telegram-pair`: the session's steps over stand-ins for
/// Telegram, the real lease and the real settings commit; then the child
/// process itself.
enum HostContractPairing {
    static let token = "123456789:SYNTHETIC_pairing_token_AAEyyyyyyyyyyyyyy"

    @MainActor
    final class Lab {
        var out: [[String: Any]] = []
        var applied: [[String: Any]] = []
        var receipts: [String] = []
        var scans = 0
        var found: MenuTelegramScan = .waiting
        var tokenOK = true
        let pairing = MenuPairingLease()

        /// Stand-ins the checks steer.
        var storageProblem: String?
        var lease: TelegramPairSession.Lease?
        var probeReason = "Telegram refused this token"
        var chatGate: CheckedContinuation<Void, Never>?
        var holdChatProbe = false
        var applyGate: CheckedContinuation<Void, Never>?
        var holdApply = false

        func session(waitSeconds: Double = 2) -> TelegramPairSession {
            let seams = TelegramPairSession.Seams(
                probe: { _ in self.tokenOK ? ["ok": true, "bot_username": "lab_bot"] : ["ok": false, "reason": self.probeReason] },
                scan: { _, _ in self.scans += 1; return self.found },
                chatProbe: { _, _ in
                    if self.holdChatProbe { await withCheckedContinuation { self.chatGate = $0 } }
                    return SetupAPICore.TelegramChatProbe()
                },
                apply: { request, receipt, checkpoint in
                    self.applied.append(request)
                    self.receipts.append(receipt)
                    // (Held here: the request is being prepared, nothing is written yet.)
                    if self.holdApply { await withCheckedContinuation { self.applyGate = $0 } }
                    return await MenuSettings.apply(request, checkpoint: checkpoint, origin: "telegram-pair", pairingReceipt: receipt)
                },
                prepareStorage: { self.storageProblem ?? TelegramPairSession.Seams.prepareRoots() },
                leaseBegin: { self.lease ?? TelegramPairSession.Seams.begin(self.pairing) },
                leaseEnd: { self.pairing.end() }, leaseHeld: { self.pairing.held },
                waitSeconds: waitSeconds, scanEverySeconds: 0.05)
            return TelegramPairSession(seams: seams) { self.out.append($0) }
        }

        func last() -> [String: Any] { out.last ?? [:] }
        func wait(_ seconds: Double, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
            await HostContractLab.waitUntilAsync(seconds, condition)
        }
    }

    static func stored(_ key: String) -> String? { (try? KeychainHelper.strictSnapshot())?[key] }
    static var leaseFree: Bool { UnleasedInstances.probe(StoragePaths.dataRoot) == .free }
    static var receipt: Any? { HostDiscover.reply()["telegram_pair_operation"] }

    @MainActor
    static func run(_ log: HostCheckLog) async {
        await freshInstall(log)
        await cancelled(log)
        await inFlight(log)
        await confirmed(log)
        child(log)
    }

    /// On an install with no roots yet, and with a lock that cannot be
    /// taken: never "a Briglia is running".
    @MainActor
    private static func freshInstall(_ log: HostCheckLog) async {
        let fm = FileManager.default
        let lab = Lab()
        var session = lab.session()
        let absent = !fm.fileExists(atPath: StoragePaths.dataRoot.path)
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-0\",\"token\":\"\(token)\"}")
        log.check("TS1 on an install with no storage yet the token step prepares it and takes the lease (never `running`)",
                  absent && lab.last()["ok"] as? Bool == true && lab.pairing.held && fm.fileExists(atPath: StoragePaths.dataRoot.path), "\(lab.last())")
        await session.end()
        session = lab.session()
        lab.storageProblem = "the data folder is not a folder"
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-0\",\"token\":\"\(token)\"}")
        lab.storageProblem = nil
        log.check("TS2 storage that cannot be prepared answers `storage` with the reason, and takes no lease",
                  lab.last()["code"] as? String == "storage" && (lab.last()["message"] as? String)?.contains("not a folder") == true && leaseFree)
        if getuid() != 0 {
            let lock = InstanceLease.lockURL.path
            chmod(lock, 0o000)
            session = lab.session()
            await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-0\",\"token\":\"\(token)\"}")
            chmod(lock, 0o600)
            log.check("TS3 a lock file that cannot be opened answers `storage`, not `running`: nobody is shown to hold the lease",
                      lab.last()["ok"] as? Bool == false && lab.last()["code"] as? String == "storage", "\(lab.last())")
        }
        // A probe failure that quotes the request.
        session = lab.session()
        lab.tokenOK = false
        lab.probeReason = "HTTP 404 from https://api.telegram.org/bot\(token)/getMe"
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-0\",\"token\":\"\(token)\"}")
        lab.tokenOK = true
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: lab.last())) ?? Data(), as: UTF8.self)
        log.check("TS4 a failure text that quotes the request never carries the token, whole or its secret half",
                  lab.last()["code"] as? String == "token_refused" && !text.contains(token) && !text.contains(String(token.split(separator: ":")[1]))
                  && text.contains("HTTP 404"), text)
    }

    /// A cancel while a step is in flight: nothing that was not already
    /// being written is written afterwards.
    @MainActor
    private static func inFlight(_ log: HostCheckLog) async {
        func ready(_ lab: Lab, _ operation: String) async -> TelegramPairSession {
            let session = lab.session()
            lab.found = .found(chatId: "4242", name: "Tester")
            await session.handle(line: "{\"op\":\"token\",\"operation\":\"\(operation)\",\"token\":\"\(token)\"}")
            await session.handle(line: "{\"op\":\"wait\"}")
            _ = await lab.wait(3) { lab.last()["event"] as? String == "candidate" }
            return session
        }
        let before = stored(KeychainHelper.telegramChatIdKey)

        // While Telegram is asked about the chat.
        let lab1 = Lab()
        let session1 = await ready(lab1, "op-P")
        lab1.holdChatProbe = true
        let probing = Task { @MainActor in await session1.handle(line: "{\"op\":\"confirm\"}") }
        _ = await lab1.wait(3) { lab1.chatGate != nil }
        session1.requestCancel()
        lab1.chatGate?.resume()
        await probing.value
        await session1.end()
        log.check("TF1 a cancel while the chat is being checked: no settings request is made, nothing is paired, the lease is released",
                  lab1.applied.isEmpty && !session1.paired && leaseFree && stored(KeychainHelper.telegramChatIdKey) == before && receipt is NSNull)

        // While the save is being prepared (before its last checkpoint).
        let lab2 = Lab()
        let session2 = await ready(lab2, "op-Q")
        lab2.holdApply = true
        let saving = Task { @MainActor in await session2.handle(line: "{\"op\":\"confirm\"}") }
        _ = await lab2.wait(3) { lab2.applyGate != nil }
        session2.requestCancel()
        lab2.applyGate?.resume()
        await saving.value
        await session2.end()
        log.check("TF2 a cancel while the save is being prepared stops it at its checkpoint: nothing is written, no receipt, not paired",
                  lab2.applied.count == 1 && !session2.paired && leaseFree && stored(KeychainHelper.telegramChatIdKey) == before && receipt is NSNull
                  && !lab2.out.contains { $0["paired"] as? Bool == true })
        // A line after the cancel is answered as cancelled.
        let lab3 = Lab()
        let session3 = await ready(lab3, "op-R")
        session3.requestCancel()
        await session3.handle(line: "{\"op\":\"confirm\"}")
        log.check("TF3 once a cancel was seen, a later confirm is answered cancelled and saves nothing",
                  lab3.last()["cancelled"] as? Bool == true && lab3.applied.isEmpty && session3.finished && leaseFree)

        // The cancel arrives while the settings writer is past its own
        // checks and has not begun its durable phase (the other thread's
        // cancel, played inside that interval).
        let lab4 = Lab()
        let session4 = await ready(lab4, "op-S")
        var looked = 0
        let cancel4 = session4.cancel
        SettingsWriter.beforeLastLookForTesting = { looked += 1; cancel4.set() }
        await session4.handle(line: "{\"op\":\"confirm\"}")
        SettingsWriter.beforeLastLookForTesting = nil
        await session4.handle(line: "{\"op\":\"cancel\"}")
        log.check("TF4 a cancel between the writer's own checks and its durable phase: the last look refuses, nothing is saved, no receipt, not paired, answered cancelled",
                  looked == 1 && lab4.applied.count == 1 && !session4.paired && !session4.cancel.durableBegun && leaseFree
                  && stored(KeychainHelper.telegramChatIdKey) == before && receipt is NSNull
                  && !lab4.out.contains { $0["paired"] as? Bool == true } && lab4.last()["cancelled"] as? Bool == true,
                  "looked=\(looked) \(lab4.out)")
        log.check("TF5 the writer's hook is taken down after the commit", SettingsWriter.lastLookBeforeDurable == nil)

        // The cancel arrives after the durable phase began: the batch is
        // wholly written and the pairing is reported as made.
        let lab5 = Lab()
        let session5 = await ready(lab5, "op-T")
        let cancel5 = session5.cancel
        let tokenBefore = stored(KeychainHelper.telegramBotTokenKey)
        SettingsWriter.afterSecretsWriteForTesting = { cancel5.set() }
        await session5.handle(line: "{\"op\":\"confirm\"}")
        SettingsWriter.afterSecretsWriteForTesting = nil
        log.check("TF6 a cancel after the durable phase began does not undo it: the bot, the chat and the receipt are saved in one batch and the answer is paired",
                  session5.paired && session5.cancel.durableBegun && lab5.out.contains { $0["paired"] as? Bool == true }
                  && stored(KeychainHelper.telegramChatIdKey) == "4242" && receipt as? String == "op-T" && leaseFree,
                  "\(lab5.out) receipt=\(receipt)")
        // (Back to what the next checks start from.)
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: tokenBefore, KeychainHelper.telegramChatIdKey: before,
                                       KeychainHelper.telegramPairOperationKey: nil])
    }

    @MainActor
    private static func cancelled(_ log: HostCheckLog) async {
        // A bot configured BEFORE this attempt, by other means.
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: "111:OLD_SYNTHETIC_token_zzzzzzzzzzzzzzzzzzzzzzzz", KeychainHelper.telegramChatIdKey: "7"])
        let lab = Lab()
        var session = lab.session()
        await session.handle(line: "{\"op\":\"wait\"}")
        log.check("TP1 a wait before the token is refused", lab.last()["code"] as? String == "no_token")
        lab.tokenOK = false
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-A\",\"token\":\"\(token)\"}")
        log.check("TP2 a token Telegram refuses takes no lease", lab.last()["ok"] as? Bool == false && lab.last()["code"] as? String == "token_refused" && leaseFree)
        lab.tokenOK = true
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op A\",\"token\":\"\(token)\"}")
        log.check("TP3 an operation id that is not one is refused", lab.last()["code"] as? String == "invalid_operation" && leaseFree)
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-A\",\"token\":\"\(token)\"}")
        log.check("TP4 an accepted token answers the bot's handle and holds the lease as `menu-pairing`",
                  lab.last()["ok"] as? Bool == true && lab.last()["bot"] as? String == "@lab_bot" && lab.pairing.held
                  && InstanceLease.holderLabel() == "menu-pairing")
        await session.handle(line: "{\"op\":\"confirm\"}")
        log.check("TP5 a confirm before anyone was found is refused and saves nothing", lab.last()["code"] as? String == "no_candidate" && lab.applied.isEmpty)
        lab.found = .found(chatId: "4242", name: "Tester (@tester)")
        await session.handle(line: "{\"op\":\"wait\"}")
        let got = await lab.wait(3) { lab.last()["event"] as? String == "candidate" }
        log.check("TP6 a wait answers the person who wrote to the bot", got && lab.last()["name"] as? String == "Tester (@tester)" && lab.last()["user"] as? String == "4242")
        await session.handle(line: "{\"op\":\"cancel\"}")
        log.check("TP7 cancel before the save: nothing is paired, the lease is released, the session is over",
                  lab.last()["cancelled"] as? Bool == true && lab.applied.isEmpty && session.finished && !session.paired && leaseFree
                  && stored(KeychainHelper.telegramChatIdKey) == "7")
        log.check("TP8 the bot that was configured before leaves NO receipt for this attempt (\"configured\" proves nothing)",
                  receipt is NSNull && HostDiscover.reply()["telegram_configured"] as? Bool == true)

        // End of input while a wait is in flight.
        session = lab.session(waitSeconds: 30)
        lab.found = .waiting
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-B\",\"token\":\"\(token)\"}")
        await session.handle(line: "{\"op\":\"wait\"}")
        _ = await lab.wait(2) { lab.scans > 2 }
        await session.end()
        let scansAtEnd = lab.scans
        try? await Task.sleep(nanoseconds: 300_000_000)
        log.check("TP9 end of input during a wait: the scan is drained (no scan afterwards), the lease released, nothing paired",
                  session.finished && lab.scans == scansAtEnd && leaseFree && lab.applied.isEmpty && receipt is NSNull)

        // A wait that finds nobody; "not this one".
        session = lab.session(waitSeconds: 0.3)
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-C\",\"token\":\"\(token)\"}")
        await session.handle(line: "{\"op\":\"wait\"}")
        let timedOut = await lab.wait(3) { lab.last()["event"] as? String == "timeout" }
        lab.found = .found(chatId: "9", name: "Someone else")
        await session.handle(line: "{\"op\":\"wait\"}")
        _ = await lab.wait(3) { lab.last()["user"] as? String == "9" }
        await session.handle(line: "{\"op\":\"wait\"}")          // not this one
        let stillWaiting = await lab.wait(3) { lab.last()["event"] as? String == "timeout" }
        await session.handle(line: "{\"op\":\"confirm\"}")
        log.check("TP10 a wait that finds nobody times out; a second wait after a candidate means \"not this one\", and that one is never confirmed",
                  timedOut && stillWaiting && lab.last()["code"] as? String == "no_candidate" && lab.applied.isEmpty)
        await session.end()

        // A Briglia holds the lease (another process: a real child that takes it).
        let holder = HostContractLab.Child([HostContractLab.selfPath, "__host-contract-selftest", "--role", "hold-lease"],
                                           environment: HostContractLab.childEnvironment())
        _ = holder.start()
        let held = HostContractLab.waitUntil(20) { !leaseFree }
        session = lab.session()
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-D\",\"token\":\"\(token)\"}")
        log.check("TP11 with a Briglia running the token step answers `running`",
                  held && lab.last()["ok"] as? Bool == false && lab.last()["code"] as? String == "running", "\(lab.last())")
        holder.closeInput()
        _ = holder.wait(10)
        await session.end()
    }

    @MainActor
    private static func confirmed(_ log: HostCheckLog) async {
        let lab = Lab()
        let session = lab.session()
        lab.found = .found(chatId: "4242", name: "Tester")
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-E\",\"token\":\"\(token)\"}")
        await session.handle(line: "{\"op\":\"wait\"}")
        _ = await lab.wait(3) { lab.last()["event"] as? String == "candidate" }
        await session.handle(line: "{\"op\":\"confirm\"}")
        let request = lab.applied.first?["telegram"] as? [String: Any] ?? [:]
        log.check("TP12 confirm saves the bot, the chat and the receipt in ONE settings request (the receipt passed by the session itself, never as a field of the request), then answers paired",
                  lab.last()["paired"] as? Bool == true && lab.applied.count == 1 && request["token"] as? String == token
                  && request["chat_id"] as? String == "4242" && request["operation"] == nil && lab.receipts == ["op-E"], "\(lab.out) \(lab.receipts)")
        log.check("TP13 the pairing and its receipt are on disk together; the lease is released; the session is over",
                  stored(KeychainHelper.telegramBotTokenKey) == token && stored(KeychainHelper.telegramChatIdKey) == "4242"
                  && stored(KeychainHelper.telegramPairOperationKey) == "op-E" && receipt as? String == "op-E" && leaseFree && session.finished && session.paired)
        await session.handle(line: "{\"op\":\"cancel\"}")
        log.check("TP14 a cancel after the save changes nothing: the pairing and its receipt stay", receipt as? String == "op-E" && lab.last()["paired"] as? Bool == true)

        // The receipt lives in the same batch as the bot and the chat.
        let (change, _) = await SettingsCapture.prepare(origin: "selftest", label: "Telegram", acceptPending: true) {
            await SetupAPICore.apply(["telegram": ["token": token, "chat_id": "5"]], ownsLease: true, pairingReceipt: "op-F")
        }
        log.check("TP15 one prepared change carries the token, the chat and the receipt",
                  change?.touchedKeys.isSuperset(of: [KeychainHelper.telegramChatIdKey, KeychainHelper.telegramPairOperationKey]) == true
                  && stored(KeychainHelper.telegramPairOperationKey) == "op-E")
        // A pairing saved any other way clears an older receipt with it.
        let plain = await MenuSettings.apply(["telegram": ["token": token, "chat_id": "6"]], checkpoint: {}, origin: "selftest")
        log.check("TP16 a pairing saved without a session clears the older receipt in the same save",
                  plain["ok"] as? Bool == true && stored(KeychainHelper.telegramChatIdKey) == "6" && receipt is NSNull)
        // A save that is not the session's, carrying a field named
        // `operation`: ignored, as every unknown field always was.
        let carried = await MenuSettings.apply(["telegram": ["token": token, "chat_id": "7", "operation": "op-G"]], checkpoint: {}, origin: "selftest")
        let afterCarried = receipt
        let odd = await MenuSettings.apply(["telegram": ["token": token, "chat_id": "8", "operation": "import/1"]], checkpoint: {}, origin: "selftest")
        log.check("TP17 a Telegram save that is not the pairing session's ignores a field named `operation`, as every unknown field always was: it writes no receipt, and a value no receipt could be is no refusal",
                  carried["ok"] as? Bool == true && afterCarried is NSNull && odd["ok"] as? Bool == true
                  && stored(KeychainHelper.telegramChatIdKey) == "8" && receipt is NSNull,
                  "\(carried) \(String(describing: afterCarried)) \(odd)")
        linkedLock(log)
    }

    /// The session's lease, as the real child takes it, when the instance
    /// lock file is a link to a user's file, or that file under a second
    /// name: refused, the file keeps its contents.
    @MainActor
    private static func linkedLock(_ log: HostCheckLog) {
        let fm = FileManager.default
        let lockPath = InstanceLease.lockURL.path
        let base = StoragePaths.dataRoot.deletingLastPathComponent().appendingPathComponent("users-lock-\(UUID().uuidString.prefix(6))").path
        try? fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: base) }
        let userFile = base + "/notes.txt"
        try? Data("keep".utf8).write(to: URL(fileURLWithPath: userFile))
        let saved = try? Data(contentsOf: URL(fileURLWithPath: lockPath))
        func attempt() -> TelegramPairSession.Lease {
            let seams = TelegramPairSession.Seams.live()
            let lease = seams.leaseBegin()
            seams.leaseEnd()
            return lease
        }
        unlink(lockPath)
        symlink(userFile, lockPath)
        let viaLink = attempt()
        unlink(lockPath)
        let hardLinked = link(userFile, lockPath) == 0
        let viaSecondName = attempt()
        // A link to a file someone holds locked, and a FIFO: `storage` as
        // well, at once, and the file is not opened again to look at it.
        unlink(lockPath)
        let lockedFile = base + "/locked.txt"
        try? Data("keep".utf8).write(to: URL(fileURLWithPath: lockedFile))
        let holder = open(lockedFile, O_RDONLY | O_CLOEXEC)
        let heldElsewhere = holder >= 0 && flock(holder, LOCK_EX | LOCK_NB) == 0
        symlink(lockedFile, lockPath)
        let viaLockedLink = attempt()
        if holder >= 0 { close(holder) }
        unlink(lockPath)
        let fifo = mkfifo(lockPath, 0o600) == 0
        // (Off the main thread, bounded: an open that waits on the FIFO
        // must fail this check, not hang the group.)
        final class Box: @unchecked Sendable { var lease: TelegramPairSession.Lease? }
        let fifoBox = Box()
        let fifoDone = DispatchSemaphore(value: 0)
        let fifoSeams = TelegramPairSession.Seams.live()
        nonisolated(unsafe) let begin = fifoSeams.leaseBegin
        let fifoStarted = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().async { fifoBox.lease = begin(); fifoDone.signal() }
        let fifoFinished = fifoDone.wait(timeout: .now() + 5) == .success
        let fifoTook = ProcessInfo.processInfo.systemUptime - fifoStarted
        if fifoFinished {
            fifoSeams.leaseEnd()
        } else {
            // A reader waits on the FIFO: a writer lets it go.
            let writer = open(lockPath, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if writer >= 0 { close(writer) }
            _ = fifoDone.wait(timeout: .now() + 5)
        }
        let viaFifo = fifoBox.lease ?? .running
        unlink(lockPath)
        if let saved { try? saved.write(to: URL(fileURLWithPath: lockPath)) }
        let plain = attempt()
        func refused(_ lease: TelegramPairSession.Lease) -> Bool { if case .storage = lease { return true }; return false }
        func held(_ lease: TelegramPairSession.Lease) -> Bool { if case .held = lease { return true }; return false }
        log.check("TP18 the pairing session takes its lease only on a plain lock file of its own: a link to a user's file, or that file under a second name, is refused (storage) and the file keeps its contents; a plain lock file is taken as before",
                  refused(viaLink) && hardLinked && refused(viaSecondName) && held(plain)
                  && (try? String(contentsOfFile: userFile, encoding: .utf8)) == "keep",
                  "\(viaLink) \(viaSecondName) \(plain)")
        log.check("TP19 a lock file it refuses is not opened again: a link to a file someone holds locked answers storage (not running), and a FIFO answers storage at once (nothing waits on it)",
                  heldElsewhere && refused(viaLockedLink) && fifo && fifoFinished && refused(viaFifo) && fifoTook < 2,
                  "\(viaLockedLink) \(viaFifo) \(fifoTook)")

        // The plain lock file, held by someone else: `running`, decided from
        // the acquisition's own descriptor; the lock is not looked at again
        // by its path.
        let other = open(lockPath, O_RDWR | O_CLOEXEC)
        let otherHolds = other >= 0 && flock(other, LOCK_EX | LOCK_NB) == 0
        final class Flag: @unchecked Sendable { var set = false }
        let probed = Flag()
        TelegramPairSession.Seams.beforeProbeForTesting = { probed.set = true }
        let contended = attempt()
        TelegramPairSession.Seams.beforeProbeForTesting = nil
        if other >= 0 { close(other) }
        func running(_ lease: TelegramPairSession.Lease) -> Bool { if case .running = lease { return true }; return false }
        log.check("TP20 a plain lock file held by another process answers running from the session's own attempt, without a second look at the lock by its path",
                  otherHolds && running(contended) && !probed.set, "\(contended) probed=\(probed.set)")

        // Any other failure of its own attempt (here a lock error that is
        // neither a refused file nor contention): storage, without a second
        // look at the lock by its path.
        let failing = MenuPairingLease()
        failing.plainFileOnly = true
        failing.acquireOverride = { false }
        failing.lastFailure = InstanceLease.LeaseError("flock failed: No locks available")
        probed.set = false
        TelegramPairSession.Seams.beforeProbeForTesting = { probed.set = true }
        let otherError = TelegramPairSession.Seams.begin(failing)
        TelegramPairSession.Seams.beforeProbeForTesting = nil
        log.check("TP22 any other failure of the session's own attempt answers storage, without a second look at the lock by its path",
                  refused(otherError) && !probed.set, "\(otherError) probed=\(probed.set)")

        // The first pairing under a strict umask: the lock file it makes is
        // 0600, so an ordinary start afterwards opens it and takes the lease.
        unlink(lockPath)
        let maskBefore = umask(0o277)
        let firstUnderMask = attempt()
        umask(maskBefore)
        var lockMode = stat()
        _ = stat(lockPath, &lockMode)
        var ordinaryStart = false
        if case .success(let lease) = InstanceLease.acquire(label: "daemon") {
            ordinaryStart = true
            lease.release()
        }
        log.check("TP21 the lock file the pairing session makes under a strict umask (0277) is 0600, and an ordinary start afterwards takes the lease",
                  held(firstUnderMask) && lockMode.st_mode & 0o777 == 0o600 && ordinaryStart,
                  "\(firstUnderMask) mode=\(String(lockMode.st_mode & 0o777, radix: 8)) ordinary=\(ordinaryStart)")
        unlink(lockPath)
        if let saved { try? saved.write(to: URL(fileURLWithPath: lockPath)) }
    }

    /// The real child, with the development stand-in for Telegram.
    private static func child(_ log: HostCheckLog) {
        let environment = HostContractLab.childEnvironment([TelegramPairSession.fakeKey: "1"])
        let arguments = [HostContractLab.selfPath, "setup-api", "telegram-pair"]
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: String?.none, KeychainHelper.telegramChatIdKey: String?.none,
                                       KeychainHelper.telegramPairOperationKey: String?.none])
        let tokenLine = "{\"op\":\"token\",\"operation\":\"op-G\",\"token\":\"\(token)\"}"

        // SIGTERM after the token.
        var process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send(tokenLine)
        let held = HostContractLab.waitUntil(20) { InstanceLease.holderLabel() == "menu-pairing" && !leaseFree }
        kill(process.pid, SIGTERM)
        let termed = process.wait(15)
        log.check("TC1 SIGTERM before the save: the child ends (143), the lease is released, nothing is paired",
                  held && termed == 143 && leaseFree && stored(KeychainHelper.telegramBotTokenKey) == nil && receipt is NSNull, process.text)

        // End of input after the token (the caller died).
        process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send(tokenLine)
        _ = HostContractLab.waitUntil(20) { !leaseFree }
        process.closeInput()
        let eof = process.wait(15)
        log.check("TC2 end of input: the child ends by itself (0), the lease is released, nothing is paired",
                  eof == 0 && leaseFree && stored(KeychainHelper.telegramBotTokenKey) == nil, process.text)

        // The whole dialogue.
        process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send(tokenLine)
        process.send("{\"op\":\"wait\"}")
        let candidate = HostContractLab.waitUntil(20) { process.text.contains("\"event\":\"candidate\"") }
        process.send("{\"op\":\"confirm\"}")
        let done = process.wait(30)
        log.check("TC3 the dialogue on stdin and stdout pairs, with the receipt, and the child exits 0 with the lease released",
                  candidate && done == 0 && process.text.contains("\"paired\":true") && stored(KeychainHelper.telegramChatIdKey) == "4242"
                  && receipt as? String == "op-G" && leaseFree, process.text)
        log.check("TC4 the token is never in the child's output", !process.text.contains(token))

        // SIGTERM after the save.
        process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send("{\"op\":\"token\",\"operation\":\"op-H\",\"token\":\"\(token)\"}")
        process.send("{\"op\":\"wait\"}")
        _ = HostContractLab.waitUntil(20) { process.text.contains("\"event\":\"candidate\"") }
        process.send("{\"op\":\"confirm\"}")
        _ = HostContractLab.waitUntil(20) { process.text.contains("\"paired\":true") }
        kill(process.pid, SIGTERM)
        _ = process.wait(15)
        log.check("TC5 a signal after the save: the pairing is wholly there with its receipt", receipt as? String == "op-H" && leaseFree)

        // During the confirmation (the chat check takes three seconds here):
        // a signal, a cancel line, the end of input.
        let slow = HostContractLab.childEnvironment([TelegramPairSession.fakeKey: "slow"])
        for (label, how) in [("SIGTERM", 0), ("a cancel line", 1), ("the end of input", 2)] {
            process = HostContractLab.Child(arguments, environment: slow)
            _ = process.start()
            process.send("{\"op\":\"token\",\"operation\":\"op-S\(how)\",\"token\":\"\(token)\"}")
            process.send("{\"op\":\"wait\"}")
            let found = HostContractLab.waitUntil(20) { process.text.contains("\"event\":\"candidate\"") }
            process.send("{\"op\":\"confirm\"}")
            usleep(700_000)
            switch how {
            case 0: kill(process.pid, SIGTERM)
            case 1: process.send("{\"op\":\"cancel\"}")
            default: process.closeInput()
            }
            let status = process.wait(20)
            log.check("TC6 \(label) during the confirmation: nothing is paired, no receipt of this attempt, the lease is released, the child ends",
                      found && status == (how == 0 ? 143 : 0) && !process.text.contains("\"paired\":true") && receipt as? String == "op-H" && leaseFree
                      && (how != 1 || process.text.contains("\"cancelled\":true")), "\(String(describing: status)) \(process.text)")
        }
    }
}

/// A real hosted daemon from this binary: the in-place restart, the exit
/// records, signals, the lease, the keep-awake setting.
enum HostContractDaemon {
    static func start(_ extra: [String: String], hosted nonce: String?) -> HostContractLab.Child {
        var environment = HostContractLab.childEnvironment(extra)
        if let nonce {
            environment[HostContext.hostKey] = "mac-app/1"
            environment[HostContext.nonceKey] = nonce
        }
        let child = HostContractLab.Child([HostContractLab.selfPath, "daemon"], environment: environment)
        _ = child.start()
        return child
    }

    static func status(_ timeout: Double = 5) -> [String: Any]? {
        HostContractLab.request(["type": "host_status"], reply: "host_status_result", timeout: timeout)
    }

    static func ready(_ child: HostContractLab.Child, _ seconds: Double = 90) -> [String: Any]? {
        var reply: [String: Any]?
        _ = HostContractLab.waitUntil(seconds) {
            guard child.process.isRunning else { return true }
            reply = status(2)
            return reply?["pid"] as? Int == Int(child.pid)
        }
        return reply?["pid"] as? Int == Int(child.pid) ? reply : nil
    }

    static func exitRecord() -> [String: Any]? { HostContractLab.json(HostFiles.exit) }
    static func intent() -> HostIntent.Record? { HostIntent.read().value }

    static func run(_ log: HostCheckLog) async {
        restartAndQuit(log)
        signalAndInterruptedRestart(log)
        restartOvertaken(log)
        arrivingDuringRestart(log)
        updateExecAtEntry(log)
        leases(log)
        fullMode(log)
    }

    /// What the stand-in servers of `fullMode` were asked.
    final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ request: String) { lock.lock(); lines.append(String(request.prefix(200))); lock.unlock() }
        func count(_ part: String) -> Int { lock.lock(); defer { lock.unlock() }; return lines.filter { $0.contains(part) }.count }
    }

    /// A hosted daemon with a provider and Telegram stored: full mode on
    /// stand-ins bound to this machine only (a local model address that is
    /// never asked at a start, and a Telegram stand-in).
    private static func fullMode(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        let asked = Asked()
        guard let server = LoopbackHTTP.start({ request in
            asked.add(request)
            return (200, request.contains("/getUpdates") ? "{\"ok\":true,\"result\":[]}" : "{\"ok\":true,\"result\":true}")
        }) else { return log.check("DF0 the lab's loopback server starts", false) }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        try? KeychainHelper.saveBatch([
            KeychainHelper.llmProviderKey: "openai_compatible",
            KeychainHelper.openAICompatibleBaseURLKey: base + "/v1",
            KeychainHelper.openAICompatibleModelKey: "lab-model",
            KeychainHelper.openAICompatibleApiKeyKey: "lab-key-SYNTHETIC",
            KeychainHelper.assistantNameKey: "Nora",
            KeychainHelper.telegramBotTokenKey: HostContractPairing.token, KeychainHelper.telegramChatIdKey: "4242",
        ])
        let daemon = start(["BRIGLIA_TELEGRAM_API_BASE": base + "/bot"], hosted: "lab-nonce-9")
        defer { daemon.kill9() }
        guard let first = ready(daemon) else { return log.check("DF1 a hosted daemon with a provider and Telegram stored starts", false, daemon.text) }
        let channels = first["channels"] as? [String: Any] ?? [:]
        let display = first["display"] as? [String: Any] ?? [:]
        log.check("DF1 a hosted daemon with a local model address and Telegram stored answers host_status in full mode",
                  first["mode"] as? String == "full" && channels["telegram"] as? Bool == true && display["model"] as? String == "lab-model"
                  && display["assistant_name"] as? String == "Nora" && (first["owner"] as? [String: Any])?["kind"] as? String == "host", "\(first)")
        _ = HostContractLab.waitUntil(15) { asked.count("/getUpdates") > 0 }
        log.check("DF2 its Telegram requests go to the stand-in, and the model address is not asked at a start",
                  asked.count("/getUpdates") > 0 && asked.count("/v1") == 0, "updates \(asked.count("/getUpdates")) model \(asked.count("/v1"))")
        let quit = HostContractLab.quit(attempt: "f1", seq: 995, instance: first["instance_id"] as? String ?? "", condition: "confirmed")
        let code = daemon.wait(40)
        let record = exitRecord()
        log.check("DF3 a confirmed stop ends it: accepted, exit 0, the record `stop`, the intent `stopped`",
                  quit?["decision"] as? String == "accepted" && code == 0 && record?["reason"] as? String == "stop"
                  && intent()?.desired == HostIntent.stopped && intent()?.requestID == "f1",
                  "\(String(describing: quit)) \(String(describing: code)) \(String(describing: record))\n\(daemon.text.suffix(400))")
    }

    private static func restartAndQuit(_ log: HostCheckLog) {
        let daemon = start([:], hosted: "lab-nonce-1")
        defer { daemon.kill9() }
        guard let first = ready(daemon) else { return log.check("DA1 a hosted daemon starts and answers host_status", false, daemon.text) }
        let instance = first["instance_id"] as? String ?? ""
        let owner = first["owner"] as? [String: Any] ?? [:]
        log.check("DA1 a hosted daemon answers host_status: kind host, its nonce, image 1, setup mode, the kernel's start time",
                  owner["kind"] as? String == "host" && owner["nonce"] as? String == "lab-nonce-1" && first["image"] as? Int == 1
                  && first["mode"] as? String == "setup" && HostContext.isInstanceID(instance) && first["start_time"] is Int, "\(first)")
        log.check("DA1b the running owner's host_status lists its capabilities, the same list as setup-api status",
                  first["capabilities"] as? [String] == SetupAPICore.capabilities && (first["capabilities"] as? [String])?.contains("unpair_checked") == true,
                  "\(String(describing: first["capabilities"]))")
        log.check("DA2 a start under a host records no tool folders and leaves no exit record",
                  !FileManager.default.fileExists(atPath: HostFiles.lastPath.path) && exitRecord() == nil)
        keepAwake(log)

        // An attempt closed before the restart.
        let cancel = HostContractLab.request(["type": "quit_cancel", "attempt": "r1", "seq": 500], reply: "quit_cancel_result")
        let closed = HostContractLab.quit(attempt: "r1", seq: 500, instance: instance)
        log.check("DA3 before the restart the cancelled attempt is refused", cancel?["decision"] as? String == "cancelled" && closed?["reason"] as? String == "cancelled")

        // The in-place restart, with a connection held across it.
        let held = TestChatClient.connect(path: AppChatSocketServer.socketURL.path)
        _ = HostContractLab.request(["type": "command", "line": "/restart"], reply: "command_result", timeout: 15)
        var second: [String: Any]?
        let restarted = HostContractLab.waitUntil(90) {
            second = status(2)
            return second?["image"] as? Int == 2
        }
        log.check("DA4 /restart: the same process, the same instance, the same start time, the next image",
                  restarted && second?["pid"] as? Int == Int(daemon.pid) && second?["instance_id"] as? String == instance
                  && second?["start_time"] as? Int == first["start_time"] as? Int && daemon.process.isRunning
                  && (second?["owner"] as? [String: Any])?["kind"] as? String == "host", "\(String(describing: second))\n\(daemon.text.suffix(600))")
        log.check("DA4a setup mode reports idle and zero turns in each image",
                  HostActivityReading(first)?.idle(after: 0) == true && second?["mode"] as? String == "setup"
                    && HostActivityReading(second)?.idle(after: 0) == true)
        log.check("DA5 the restart's record is gone once the new image runs, and a hosted restart still records no tool folders",
                  exitRecord() == nil && !FileManager.default.fileExists(atPath: HostFiles.lastPath.path))
        // The connection the old image accepted: its peer sees the end of
        // the stream, not silence.
        var ended = false
        if let held {
            let deadline = Date().addingTimeInterval(10)
            var chunk = [UInt8](repeating: 0, count: 65536)
            while Date() < deadline, !ended {
                var pfd = pollfd(fd: held.fd, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 250) > 0 { ended = read(held.fd, &chunk, chunk.count) <= 0 }
            }
            held.closeConnection()
        }
        log.check("DA5b a connection held across the in-place restart sees the end of its stream", ended)

        // The same attempt across the restart is decided afresh; it ends the daemon.
        let afresh = HostContractLab.quit(attempt: "r1", seq: 500, instance: instance)
        // A signal right after the accepted quit does not turn the promised
        // graceful exit into a forced one.
        kill(daemon.pid, SIGTERM)
        let code = daemon.wait(40)
        let record = exitRecord()
        log.check("DA6 the same attempt sent to the new image is decided afresh (accepted)", afresh?["decision"] as? String == "accepted", "\(String(describing: afresh))")
        log.check("DA7 the daemon ends with exit 0, also with a SIGTERM right behind the accepted quit", code == 0, "\(String(describing: code))\n\(daemon.text.suffix(600))")
        log.check("DA8 the intent says stopped with the attempt's id; the exit record says stop, this launch, this instance, image 2, that id and generation",
                  intent()?.desired == "stopped" && intent()?.requestID == "r1" && intent()?.writer == "cli" && intent()?.counter == 1
                  && record?["reason"] as? String == "stop" && record?["nonce"] as? String == "lab-nonce-1" && record?["instance_id"] as? String == instance
                  && record?["image"] as? Int == 2 && record?["request_id"] as? String == "r1" && record?["intent_counter"] as? Int == 1, "\(String(describing: record))")
        log.check("DA9 the lease is free after the exit", UnleasedInstances.probe(StoragePaths.dataRoot) == .free)
    }

    /// The keep-awake setting on the running daemon: saved by another
    /// process, forwarded to the owner, followed at once.
    private static func keepAwake(_ log: HostCheckLog) {
        #if os(macOS)
        let before = status()?["keep_awake"] as? [String: Any] ?? [:]
        log.check("DK1 the daemon keeps the computer awake: wanted, held, confirmed by the system",
                  before["wanted"] as? Bool == true && before["held"] as? Bool == true && before["confirmed"] as? String == "yes", "\(before)")
        let apply = HostContractLab.run([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment(),
                                        input: "{\"keep_awake\":{\"enabled\":false}}", timeout: 60)
        let reply = HostContractLab.lastJSONLine(apply.output)
        var after: [String: Any] = [:]
        let off = HostContractLab.waitUntil(8) {
            after = status()?["keep_awake"] as? [String: Any] ?? [:]
            return after["held"] as? Bool == false
        }
        log.check("DK2 `setup-api apply` turns it off on the running daemon: applied by the owner, released, and the system no longer lists it",
                  reply?["ok"] as? Bool == true && (reply?["applied"] as? [String]) == ["keep_awake"] && off && after["wanted"] as? Bool == false
                  && after["confirmed"] as? String == "no", "\(apply.output) \(after)")
        log.check("DK3 discover reports the saved choice", HostDiscover.reply()["keep_awake"] as? Bool == false)
        _ = HostContractLab.run([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment(),
                                input: "{\"keep_awake\":{\"enabled\":\"default\"}}", timeout: 60)
        let on = HostContractLab.waitUntil(8) { (status()?["keep_awake"] as? [String: Any])?["confirmed"] as? String == "yes" }
        log.check("DK4 back to the default (on): held and confirmed again", on)
        #endif
    }

    private static func signalAndInterruptedRestart(_ log: HostCheckLog) {
        let before = try? Data(contentsOf: HostFiles.intent)
        var daemon = start([:], hosted: "lab-nonce-2")
        guard ready(daemon) != nil else { daemon.kill9(); return log.check("DS1 the daemon starts again", false, daemon.text) }
        kill(daemon.pid, SIGTERM)
        let code = daemon.wait(40)
        let record = exitRecord()
        log.check("DS1 a SIGTERM ends it with an exit record `signal` of this launch, and never touches the intent",
                  code == 0 && record?["reason"] as? String == "signal" && record?["nonce"] as? String == "lab-nonce-2"
                  && (try? Data(contentsOf: HostFiles.intent)) == before && before != nil, "\(String(describing: code)) \(String(describing: record))")

        daemon = start([HostReexecSeam.failKey: "1"], hosted: "lab-nonce-3")
        guard ready(daemon) != nil else { daemon.kill9(); return log.check("DS2 the daemon starts again", false, daemon.text) }
        _ = HostContractLab.request(["type": "command", "line": "/restart"], reply: "command_result", timeout: 15)
        let ended = daemon.wait(60)
        let left = exitRecord()
        log.check("DS2 a restart whose exec fails leaves the record `reexec` behind: the restart was interrupted",
                  ended != nil && ended != 0 && left?["reason"] as? String == "reexec" && left?["nonce"] as? String == "lab-nonce-3"
                  && left?["image"] as? Int == 1, "\(String(describing: ended)) \(String(describing: left))")
    }

    /// A quit accepted while a real `/restart` is past its own steps and
    /// about to exec (held there for a few seconds), with a settings save
    /// arriving at the same time: no exec, the quit's reply and the save's
    /// answer both arrive, and the exit is the graceful one.
    private static func restartOvertaken(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
        let daemon = start([HostReexecSeam.pauseKey: "20000"], hosted: "lab-nonce-8")
        defer { daemon.kill9() }
        guard let first = ready(daemon) else { return log.check("DR1 the daemon starts", false, daemon.text) }
        let instance = first["instance_id"] as? String ?? ""
        Thread.detachNewThread { _ = HostContractLab.request(["type": "command", "line": "/restart"], reply: "command_result", timeout: 20) }
        // (The restart says when it is held at its last step.)
        _ = HostContractLab.waitUntil(20) { daemon.text.contains("the restart is held before its exec") }
        usleep(300_000)
        let save = HostContractLab.Child([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment())
        _ = save.start()
        save.send("{\"keep_awake\":{\"enabled\":false}}")
        save.closeInput()
        usleep(150_000)
        let quit = HostContractLab.quit(attempt: "z1", seq: 990, instance: instance)
        let code = daemon.wait(40)
        _ = save.wait(60)
        let record = exitRecord()
        // (The pause ends when the quit is accepted, so the restart goes on
        // to its last step while the process is still there: its line in
        // the log is the proof that it gave way there, not that it slept.)
        let gaveWay = daemon.text.contains("the restart gives way and does not replace this process")
        log.check("DR1 a quit accepted while a /restart is held before its exec: the reply arrives, the restart reaches its last step and gives way (no exec: image 1), exit 0 with the record `stop`",
                  quit?["decision"] as? String == "accepted" && gaveWay && code == 0 && record?["reason"] as? String == "stop" && record?["image"] as? Int == 1
                  && record?["request_id"] as? String == "z1" && record?["nonce"] as? String == "lab-nonce-8",
                  "\(String(describing: quit)) \(String(describing: code)) \(String(describing: record))\n\(daemon.text.suffix(500))")
        let answer = HostContractLab.lastJSONLine(save.text)
        let saved = HostDiscover.reply()["keep_awake"] as? Bool
        let applied = answer?["ok"] as? Bool == true && answer?["state"] == nil
        let refused = answer?["ok"] as? Bool == false && ((answer?["error"] as? [String: Any])?["code"] as? String ?? "").isEmpty == false
        log.check("DR2 the settings save that arrived with it gets its answer before the exit, and the answer is what the store says (saved, or plainly refused; never lost)",
                  (applied && saved == false) || (refused && saved == true), "\(save.text.suffix(400)) saved=\(String(describing: saved))")
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
        // The stop took the displaced restart's announcement with it.
        log.check("DR3 after the accepted stop no restart is left announced: the next start is not that restart completing",
                  !FileManager.default.fileExists(atPath: StoragePaths.dataRoot.appendingPathComponent("upgrade_restart.json").path))
    }

    /// The lease cases without a host: what the released CLI does, and the
    /// start that takes a lease its holder left in the meantime.
    private static func leasesWithoutHost(_ log: HostCheckLog) {
        unlink(HostFiles.intent.path)
        // Without a host, the same lease cases: the outcome of the released
        // CLI. The line is written out here, not taken from the product.
        let pairingLine = "· Briglia stays off while the menu connects Telegram; it starts when that step is finished."
        func steps(_ name: String) -> String {
            let folder = StoragePaths.dataRoot.appendingPathComponent("lease-steps-\(name)").path
            try? FileManager.default.removeItem(atPath: folder)
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            return folder
        }
        func reached(_ folder: String, _ step: String) -> Bool {
            HostContractLab.waitUntil(30) { FileManager.default.fileExists(atPath: folder + "/" + step) }
        }
        func go(_ folder: String, _ step: String) { FileManager.default.createFile(atPath: folder + "/" + step + ".go", contents: nil) }
        unlink(HostFiles.exit.path)
        guard case .success(let step1) = InstanceLease.acquire(label: "menu-pairing") else { return log.check("DL7 the lab takes the lease", false) }
        let plain = start([:], hosted: nil)
        let plainCode = plain.wait(30)
        log.check("DL7 without a host, a start during the menu's Telegram pairing ends 75 with the pairing line, no other instance's message and no exit record",
                  plainCode == 75 && plain.text.contains(pairingLine) && !plain.text.contains("✖") && exitRecord() == nil,
                  "\(String(describing: plainCode)) \(plain.text.suffix(300))")

        // The pairing step ends after the start's last acquisition failed
        // and before its look at the lock: the start takes the free lease.
        var folder = steps("a")
        let late = start([LeaseStepSeam.key: folder], hosted: nil)
        defer { late.kill9() }
        let lateFailed = reached(folder, "failed")
        step1.release()
        go(folder, "failed")
        let lateProbed = reached(folder, "probed")
        go(folder, "probed")
        let lateUp = ready(late)
        log.check("DL8 without a host, a pairing step that ends between the failed acquisition and the look at the lock: the start takes the lease and runs",
                  lateFailed && lateProbed && lateUp != nil && (lateUp?["owner"] as? [String: Any])?["kind"] as? String == "terminal_daemon"
                  && InstanceLease.holderLabel() == "daemon" && exitRecord() == nil,
                  "failed=\(lateFailed) probed=\(lateProbed) \(late.text.suffix(300))")
        if let lateUp {
            _ = HostContractLab.quit(attempt: "l1", seq: 960, instance: lateUp["instance_id"] as? String ?? "")
            _ = late.wait(40)
        }

        // The same order, and the lease is taken again (another pairing
        // step) before the start can take it: the pairing wait, as ever.
        late.kill9()
        guard case .success(let step2) = InstanceLease.acquire(label: "menu-pairing") else { return log.check("DL9 the lab takes the lease", false) }
        folder = steps("b")
        let again = start([LeaseStepSeam.key: folder], hosted: nil)
        defer { again.kill9() }
        let againFailed = reached(folder, "failed")
        step2.release()
        go(folder, "failed")
        let againProbed = reached(folder, "probed")
        let retaken = InstanceLease.acquire(label: "menu-pairing")
        go(folder, "probed")
        let againCode = again.wait(30)
        if case .success(let step3) = retaken { step3.release() }
        var wasRetaken = false
        if case .success = retaken { wasRetaken = true }
        log.check("DL9 without a host, the same order with the lease taken again before the retry: exit 75 with the pairing line, never the other instance's message",
                  againFailed && againProbed && wasRetaken && againCode == 75 && again.text.contains(pairingLine) && !again.text.contains("✖") && exitRecord() == nil,
                  "failed=\(againFailed) probed=\(againProbed) retaken=\(wasRetaken) \(String(describing: againCode)) \(again.text.suffix(300))")
        again.kill9()

        // The same order, but the one that takes the free lease before the
        // retry is a chat, not a pairing step: what the start met first
        // decides, as the released CLI decided at that moment.
        guard case .success(let step4) = InstanceLease.acquire(label: "menu-pairing") else { return log.check("DL11 the lab takes the lease", false) }
        folder = steps("c")
        let raced = start([LeaseStepSeam.key: folder], hosted: nil)
        defer { raced.kill9() }
        let racedFailed = reached(folder, "failed")
        step4.release()
        go(folder, "failed")
        let racedProbed = reached(folder, "probed")
        let chat = InstanceLease.acquire(label: "chat")
        go(folder, "probed")
        let racedCode = raced.wait(30)
        var chatHeld = false
        if case .success(let held) = chat { chatHeld = true; held.release() }
        log.check("DL11 without a host, the pairing step ends and a chat takes the free lease before the retry: exit 75 with the pairing line the start met first, never the chat's message and exit 1",
                  racedFailed && racedProbed && chatHeld && racedCode == 75 && raced.text.contains(pairingLine) && !raced.text.contains("✖") && exitRecord() == nil,
                  "failed=\(racedFailed) probed=\(racedProbed) chat=\(chatHeld) \(String(describing: racedCode)) \(raced.text.suffix(300))")

        // A lock file that can be read but not opened for writing (the
        // volume became read-only after a pairing step wrote its label in
        // it): the released CLI read the label and waited for the pairing
        // step. (Not as root: nothing is unwritable to root.)
        if getuid() != 0 {
            guard case .success(let step5) = InstanceLease.acquire(label: "menu-pairing") else { return log.check("DL10 the lab takes the lease", false) }
            step5.release()
            let lock = InstanceLease.lockURL.path
            chmod(lock, 0o400)
            let readOnly = start([:], hosted: nil)
            let readOnlyCode = readOnly.wait(30)
            chmod(lock, 0o600)
            log.check("DL10 without a host, a lock file that can be read but not opened for writing, with a pairing step's label in it: exit 75 with the pairing line as the released CLI, never \"✖ cannot open\" and exit 1",
                      readOnlyCode == 75 && readOnly.text.contains(pairingLine) && !readOnly.text.contains("✖") && exitRecord() == nil,
                      "\(String(describing: readOnlyCode)) \(readOnly.text.suffix(300))")
        }
    }

    /// The second batch of real-daemon checks (a group of its own, so each
    /// stays well inside the group limit).
    static func runSecond(_ log: HostCheckLog) async {
        slowSave(log)
        leasesWithoutHost(log)
        signalWithSlowReader(log)
        forcedEnd(log)
    }

    /// Without a host, a plain SIGTERM while the caller of a settings save
    /// reads none of its answers (more than its connection's buffers hold
    /// is waiting to be written to it): the shutdown waits for no answer
    /// and ends as the released CLI does, exit 0, before the signal's own
    /// 5 s grace could force it (exit 130).
    private static func signalWithSlowReader(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        let daemon = start([:], hosted: nil)
        defer { daemon.kill9() }
        guard ready(daemon) != nil else { return log.check("DS3 a daemon without a host starts", false, daemon.text) }
        guard let slow = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) else { return log.check("DS3 the lab connects", false) }
        defer { slow.closeConnection() }
        for index in 0..<300 { slow.sendLine(["type": "host_status", "ref": "flood-\(index)"]) }
        let change = PreparedChange(origin: "lab", label: "lab", epoch: 0)
        let payload = (try? change.encoded()).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
        slow.sendLine(["type": "settings_commit", "ref": "slow-save", "change": payload])
        usleep(2_000_000)
        let began = ProcessInfo.processInfo.systemUptime
        kill(daemon.pid, SIGTERM)
        let code = daemon.wait(30)
        let took = ProcessInfo.processInfo.systemUptime - began
        log.check("DS3 without a host, a SIGTERM while a settings save's caller reads none of its answers: exit 0 as quickly as the released CLI (no wait for that answer; the signal's 5 s grace is never reached), no exit record",
                  code == 0 && took < 4.5 && exitRecord() == nil && daemon.text.contains("Shutting down"),
                  "code=\(String(describing: code)) took=\(took) \(daemon.text.suffix(400))")
    }

    /// A save that holds the writer past every limit of an accepted quit:
    /// the writer is waited for until 12 s after the acceptance, the forced
    /// end starts at 14 s, and the process has exited inside the 16 s bound
    /// (exit 0, the record `stop`). Nothing arms a wait of its own after
    /// the settling is over.
    private static func forcedEnd(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
        let daemon = start([SettingsWriter.reconcileHoldKey: "30000"], hosted: "lab-nonce-13")
        defer { daemon.kill9() }
        guard let first = ready(daemon) else { return log.check("DW3 the daemon starts", false, daemon.text) }
        let save = HostContractLab.Child([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment())
        _ = save.start()
        defer { save.kill9() }
        save.send("{\"keep_awake\":{\"enabled\":false}}")
        save.closeInput()
        let written = HostContractLab.waitUntil(30) { HostDiscover.reply()["keep_awake"] as? Bool == false }
        let began = ProcessInfo.processInfo.systemUptime
        let quit = HostContractLab.quit(attempt: "w3", seq: 998, instance: first["instance_id"] as? String ?? "", condition: "confirmed")
        let code = daemon.wait(40)
        let took = ProcessInfo.processInfo.systemUptime - began
        let record = exitRecord()
        log.check("DW3 a save that holds the writer past every limit of an accepted quit, the main actor free otherwise: the forced end starts at 14 s from the acceptance and the process ends about a second later, exit 0 with the record `stop`",
                  written && quit?["decision"] as? String == "accepted" && code == 0 && took > 13.5 && took < 15.5
                  && record?["reason"] as? String == "stop" && record?["request_id"] as? String == "w3",
                  "written=\(written) \(String(describing: quit)) code=\(String(describing: code)) took=\(took) \(String(describing: record))\n\(daemon.text.suffix(300))")
        _ = save.wait(30)
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
    }

    /// A settings save that is being written when a quit is accepted, and
    /// that holds the writer longer than a signal's shutdown would wait
    /// (as a save that waits for the old mail poller can): the exit waits
    /// for it inside the quit's one deadline, and the save's caller gets
    /// the real answer before the socket closes.
    private static func slowSave(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
        let daemon = start([SettingsWriter.reconcileHoldKey: "9500"], hosted: "lab-nonce-12")
        defer { daemon.kill9() }
        guard let first = ready(daemon) else { return log.check("DW1 the daemon starts", false, daemon.text) }
        let save = HostContractLab.Child([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment())
        _ = save.start()
        save.send("{\"keep_awake\":{\"enabled\":false}}")
        save.closeInput()
        // The save has written (the store says so) and holds the writer.
        let written = HostContractLab.waitUntil(30) { HostDiscover.reply()["keep_awake"] as? Bool == false }
        let began = ProcessInfo.processInfo.systemUptime
        let quit = HostContractLab.quit(attempt: "w1", seq: 997, instance: first["instance_id"] as? String ?? "", condition: "confirmed")
        let replied = ProcessInfo.processInfo.systemUptime - began
        let code = daemon.wait(40)
        let took = ProcessInfo.processInfo.systemUptime - began
        let saveCode = save.wait(30)
        let record = exitRecord()
        log.check("DW1 a quit accepted while a settings save holds the writer for 9.5 s more: the quit is answered at once; the exit waits for the save, longer than the 8 s a signal's shutdown waits and inside the quit's one deadline; exit 0 with the record `stop`",
                  written && quit?["decision"] as? String == "accepted" && replied < 3 && code == 0
                  && took > 8.3 && took < HostQuit.gracefulLimitSeconds
                  && record?["reason"] as? String == "stop" && record?["request_id"] as? String == "w1",
                  "written=\(written) \(String(describing: quit)) replied=\(replied) code=\(String(describing: code)) took=\(took) \(String(describing: record))\n\(daemon.text.suffix(300))")
        let answer = HostContractLab.lastJSONLine(save.text)
        log.check("DW2 the save's caller gets its real answer before the socket closes: applied, never \"the result is unknown\"",
                  saveCode == 0 && answer?["ok"] as? Bool == true && answer?["state"] == nil && !save.text.contains("unknown")
                  && HostDiscover.reply()["keep_awake"] as? Bool == false,
                  "code=\(String(describing: saveCode)) \(save.text.suffix(400))")
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
    }

    /// Connections that arrive while an in-place restart reaches its exec:
    /// each one is answered or sees the end of its stream. None is left in
    /// the new image unread.
    private static func arrivingDuringRestart(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        // (Development switches: every accepted connection waits 300 ms for
        // its close-on-exec flag, and the restart holds 1.5 s before its
        // exec. Connections arrive faster than they are taken, so one is in
        // that step when the exec comes.)
        signal(SIGPIPE, SIG_IGN)
        let daemon = start([AppChatSocketServer.acceptGapKey: "300", HostReexecSeam.pauseKey: "1500"], hosted: "lab-nonce-10")
        defer { daemon.kill9() }
        guard let first = ready(daemon, 120) else { return log.check("DC1 the daemon starts", false, daemon.text) }
        Thread.detachNewThread { _ = HostContractLab.request(["type": "command", "line": "/restart"], reply: "command_result", timeout: 20) }
        _ = HostContractLab.waitUntil(15) { daemon.text.contains("Restarting now") || FileManager.default.fileExists(atPath: StoragePaths.dataRoot.appendingPathComponent("upgrade_restart.json").path) }
        var clients: [TestChatClient] = []
        for _ in 0..<35 {
            if let client = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) { clients.append(client) }
            usleep(100_000)
        }
        var second: [String: Any]?
        _ = HostContractLab.waitUntil(90) {
            second = status(8)
            return second?["image"] as? Int == 2
        }
        // Every connection: an answer to `host_status`, or the end of the
        // stream. Silence is a connection the new image holds and never reads.
        var answered = 0, ended = 0, silent = 0
        /// What is waiting on the connection is read away: true at the end
        /// of the stream.
        func atEnd(_ fd: Int32, waitMilliseconds: Int32) -> Bool {
            var chunk = [UInt8](repeating: 0, count: 65536)
            var wait = waitMilliseconds
            while true {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, wait) > 0 else { return false }
                if read(fd, &chunk, chunk.count) <= 0 { return true }
                wait = 0
            }
        }
        for var client in clients {
            if atEnd(client.fd, waitMilliseconds: 0) { ended += 1; client.closeConnection(); continue }
            let ref = UUID().uuidString
            client.sendLine(["type": "host_status", "ref": ref])
            if client.readEvent(ofType: "host_status_result", timeoutSeconds: 6, matching: { $0["ref"] as? String == ref }) != nil {
                answered += 1
            } else if atEnd(client.fd, waitMilliseconds: 1500) {
                ended += 1
            } else {
                silent += 1
            }
            client.closeConnection()
        }
        log.check("DC1 connections made while a real /restart reaches its exec: each is answered or sees the end of its stream, none is left unread in the new image",
                  second?["image"] as? Int == 2 && second?["instance_id"] as? String == first["instance_id"] as? String
                  && silent == 0 && ended >= 1 && answered >= 1,
                  "connections=\(clients.count) answered=\(answered) ended=\(ended) silent=\(silent)")
        let quit = HostContractLab.quit(attempt: "c1", seq: 996, instance: first["instance_id"] as? String ?? "", condition: "confirmed")
        let code = daemon.wait(40)
        log.check("DC2 it then stops as asked", quit?["decision"] as? String == "accepted" && code == 0, "\(String(describing: quit)) \(String(describing: code))")
    }

    /// The update exec at a hosted daemon's entry: the updated image is the
    /// same launch, and an exec that fails is a refused start.
    private static func updateExecAtEntry(_ log: HostCheckLog) {
        func run(_ mode: String) -> (status: Int32, report: [String: Any]?, text: String) {
            unlink(HostFiles.exit.path)
            let report = StoragePaths.dataRoot.appendingPathComponent("update-exec-\(mode).json")
            unlink(report.path)
            var environment = HostContractLab.childEnvironment(["BRIGLIA_HOST_CONTRACT_REPORT": report.path])
            environment[HostContext.hostKey] = "mac-app/1"
            environment[HostContext.nonceKey] = "lab-nonce-11"
            let result = HostContractLab.run([HostContractLab.selfPath, "__host-contract-selftest", "--role", "update-exec", mode],
                                             environment: environment, timeout: 60)
            defer { unlink(report.path) }
            return (result.status, HostContractLab.json(report), result.output)
        }
        let ok = run("ok")
        log.check("DU1 the update exec at a hosted daemon's entry hands the launch on: the same instance, the next image, still the host's launch, and the restart's record is written before it",
                  ok.status == 0 && ok.report?["instance"] as? String == ok.report?["instance_before"] as? String
                  && (ok.report?["instance"] as? String ?? "").count == 32 && ok.report?["image"] as? Int == 2
                  && ok.report?["hosted"] as? Bool == true && ok.report?["record"] as? String == "reexec",
                  "status=\(ok.status) \(String(describing: ok.report)) \(ok.text.suffix(300))")
        let failed = run("fail")
        let record = exitRecord()
        log.check("DU2 an update exec that fails ends the start with exit 75 and the exit record `start_failed` of this launch",
                  failed.status == 75 && record?["reason"] as? String == "start_failed" && record?["detail"] as? String == "update exec"
                  && record?["nonce"] as? String == "lab-nonce-11",
                  "status=\(failed.status) \(String(describing: record)) \(failed.text.suffix(300))")
        unlink(HostFiles.exit.path)

        // Exercise the default executable argument from a real disposable
        // launch as well as the explicit-path checks above.
        let dir = StoragePaths.dataRoot.appendingPathComponent("disposable-launch")
        let source = UpgradeService.executableURL
        let binary = dir.appendingPathComponent(source.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            if link(source.path, binary.path) != 0 { try FileManager.default.copyItem(at: source, to: binary) }
            #if os(Linux)
            let resources = SelftestBundle.resolved(beside: source).resolvingSymlinksInPath()
            let installed = dir.appendingPathComponent(BundleCheck.bundleName)
            try copyResourceDirectory(from: resources, to: installed)
            guard let hash = UpgradeBarrier.bundleHash(resources), UpgradeBarrier.bundleHash(installed) == hash else {
                throw RuntimeError("Incomplete disposable resource bundle copy")
            }
            #else
            try FileManager.default.copyItem(at: SelftestBundle.resolved(beside: source).resolvingSymlinksInPath(),
                                             to: dir.appendingPathComponent(BundleCheck.bundleName))
            #endif
        } catch { log.check("DU3 disposable installation", false, String(describing: error)); return }
        for mode in ["ok", "fail"] {
            unlink(HostFiles.exit.path)
            var environment = HostContractLab.childEnvironment()
            environment[HostContext.hostKey] = "mac-app/1"
            environment[HostContext.nonceKey] = "lab-nonce-11"
            let result = HostContractLab.run([binary.path, "__host-contract-selftest", "--role", "update-default",
                                               mode, binary.resolvingSymlinksInPath().path], environment: environment, timeout: 60)
            let resultRecord = exitRecord()
            log.check(mode == "ok" ? "DU3 hosted launch selects its own executable by default" : "DU4 default exec failure records a refused start",
                      result.status == (mode == "ok" ? 0 : 75)
                      && resultRecord?["reason"] as? String == (mode == "ok" ? "reexec" : "start_failed")
                      && (mode == "ok" || resultRecord?["detail"] as? String == "update exec")
                      && resultRecord?["nonce"] as? String == "lab-nonce-11", result.output)
        }
        unlink(HostFiles.exit.path)
    }

    #if os(Linux)
    // The smoke build can be root-owned. Copy bytes without asking Foundation
    // to restore the builder's directory metadata as the daemon test user.
    private static func copyResourceDirectory(from source: URL, to destination: URL) throws {
        guard RuntimeFS.kind(source.path) == .directory else {
            throw RuntimeError("Expected resource directory at \(source.path)")
        }
        guard mkdir(destination.path, 0o700) == 0 else {
            throw RuntimeError("Cannot create \(destination.path): \(String(cString: strerror(errno)))")
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
            let entry = source.appendingPathComponent(name, isDirectory: false)
            let target = destination.appendingPathComponent(name, isDirectory: false)
            switch RuntimeFS.kind(entry.path) {
            case .directory:
                try copyResourceDirectory(from: entry, to: target)
            case .regular:
                try PrivateStorage.copyFileAtomically(from: entry, to: target, mode: 0o600)
            default:
                throw RuntimeError("Unexpected resource entry at \(entry.path)")
            }
        }
    }
    #endif

    private static func leases(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        unlink(HostFiles.intent.path)
        // A Briglia without a host holds the lease.
        let terminal = start(["PATH": "/opt/lab-tools/bin:relative:" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")], hosted: nil)
        defer { terminal.kill9() }
        guard let first = ready(terminal) else { return log.check("DL1 a daemon without a host starts", false, terminal.text) }
        let path = HostContractLab.json(HostFiles.lastPath)
        log.check("DL1 a daemon without a host says terminal_daemon and records its cleaned tool folders",
                  (first["owner"] as? [String: Any])?["kind"] as? String == "terminal_daemon" && (first["owner"] as? [String: Any])?["nonce"] is NSNull
                  && (path?["entries"] as? [String])?.first == "/opt/lab-tools/bin" && (path?["entries"] as? [String])?.contains("relative") == false
                  && (path?["dropped"] as? Int ?? 0) >= 1, "\(String(describing: path))")
        let hosted = start([:], hosted: "lab-nonce-4")
        let refused = hosted.wait(30)
        let held = exitRecord()
        log.check("DL2 a hosted start that finds another Briglia on the lease ends with the exit record `lease_held`",
                  refused == 1 && held?["reason"] as? String == "lease_held" && held?["nonce"] as? String == "lab-nonce-4", "\(String(describing: refused)) \(hosted.text)")
        let quit = HostContractLab.quit(attempt: "t1", seq: 900, instance: first["instance_id"] as? String ?? "")
        let code = terminal.wait(40)
        log.check("DL3 the Briglia without a host honours quit: exit 0, no intent written, no exit record of its own",
                  quit?["decision"] as? String == "accepted" && code == 0 && !FileManager.default.fileExists(atPath: HostFiles.intent.path)
                  && exitRecord()?["reason"] as? String == "lease_held", "\(String(describing: quit)) \(String(describing: code))")

        // The menu's pairing step holds the lease.
        guard case .success(let pairing) = InstanceLease.acquire(label: "menu-pairing") else { return log.check("DL4 the lab takes the lease", false) }
        let waiting = start([:], hosted: "lab-nonce-5")
        let kept = waiting.wait(30)
        pairing.release()
        log.check("DL4 a hosted start during the menu's Telegram pairing ends 75 with the exit record `pairing_wait`",
                  kept == 75 && exitRecord()?["reason"] as? String == "pairing_wait" && exitRecord()?["nonce"] as? String == "lab-nonce-5", "\(String(describing: kept))")

        // The pairing step is over; its label is still in the lock file.
        unlink(HostFiles.exit.path)
        let after = start([:], hosted: "lab-nonce-6")
        defer { after.kill9() }
        let up = ready(after)
        log.check("DL5 the label a finished pairing step left in the lock file is no holder: the next hosted start runs",
                  InstanceLease.holderLabel() != nil && up != nil && exitRecord() == nil, after.text.suffix(400).description)
        if let up {
            _ = HostContractLab.quit(attempt: "u1", seq: 950, instance: up["instance_id"] as? String ?? "")
            _ = after.wait(40)
        }

        // A start the entry refuses (the settings root is a file): a failed
        // start on record, not a crash.
        unlink(HostFiles.exit.path)
        let broken = StoragePaths.dataRoot.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("c-broken").path
        try? FileManager.default.createDirectory(atPath: broken, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: broken + "/" + StoragePaths.productDirName, contents: Data("not a folder".utf8))
        let refusedStart = start(["XDG_CONFIG_HOME": broken], hosted: "lab-nonce-7")
        let refusedCode = refusedStart.wait(40)
        log.check("DL6 a hosted start that the entry refuses (an unusable settings root) ends with the exit record `start_failed`",
                  refusedCode != nil && refusedCode != 0 && exitRecord()?["reason"] as? String == "start_failed"
                  && exitRecord()?["nonce"] as? String == "lab-nonce-7", "\(String(describing: refusedCode)) \(String(describing: exitRecord())) \(refusedStart.text.suffix(300))")
    }
}

/// The supervisor for other assistants and the default assistant's
/// in-place restart and update. A stand-in assistant (this binary in a role)
/// keeps a leftover child of its own and starts the supervisor for one other
/// assistant as the assistants page's Start does; once the supervisor holds
/// its lock and its assistant runs, it replaces itself with `execv` into a
/// real `daemon`, as `/restart` (the same program) and `/upgrade` (the next
/// program, at another path) do. That daemon's entry runs the restart
/// clean-up, the released one, before anything else.
enum HostContractSupervisor {
    static let extra = "lab-x"

    static func generation() -> String? {
        ((try? AssistantRegistry.read(.live)) ?? nil)?.record(extra)?.generation
    }

    /// The other assistant's process, from its live member lease.
    static func memberPid(_ directory: URL) -> Int32? {
        MemberLeases.list(directory).first { $0.probe == .live && $0.isAssistant }?.sidecar?.pid
    }

    static func run(_ log: HostCheckLog) {
        let shared = AssistantRegistry.Paths.live.root
        let experimental = [AssistantProfile.experimentalKey: "1"]
        let home = URL(fileURLWithPath: HostContractRoles.labTemporary).appendingPathComponent("home-\(extra)-\(UUID().uuidString.prefix(8))").path
        let added = HostContractLab.run([HostContractLab.selfPath, "profiles", "add", extra, "--name", "Lab X", "--home", home],
                                        environment: HostContractLab.childEnvironment(experimental.merging(["BRIGLIA_TEST_ADD_ONLY": "1"]) { $1 }),
                                        timeout: 90)
        guard added.status == 0, let generation = generation() else {
            log.check("SV0 the lab adds another assistant (`profiles add`, offline)", false, String(added.output.suffix(600)))
            return HostContractRound6.supervisorLock(log)
        }
        let members = MemberLeases.extraDirectory(extra, generation: generation)
        // This run's mark: every process the lab starts below carries it in
        // its environment (the supervisor and its assistant inherit it). The
        // lab stops the supervisor it started through a stop file of its
        // own (a development seam of the supervisor), never by a signal.
        let mark = UUID().uuidString
        // Another installation's supervisor (its data elsewhere, its own
        // mark, an empty registry: it runs no assistant), running through
        // the whole group: not this installation's for the status, never
        // stopped by the lab's clean-ups. It is the lab's child, ended by
        // its own handle at the end.
        let otherRoot = URL(fileURLWithPath: HostContractRoles.labTemporary).appendingPathComponent("other-install-\(UUID().uuidString.prefix(8))").path
        let otherMade = mkdir(otherRoot, 0o700) == 0
        let otherMark = mark + "-other"
        let otherStop = otherRoot + "/stop"
        let otherEnvironment = HostContractLab.childEnvironment(experimental.merging(
            ["XDG_DATA_HOME": otherRoot + "/d", "XDG_CONFIG_HOME": otherRoot + "/c", HostContractRoles.markKey: otherMark,
             "BRIGLIA_TEST_SUPERVISOR_STOP_FILE": otherStop]) { $1 })
        let otherShared = AssistantRegistry.Paths(root: MachinePaths.sharedRoot(otherEnvironment))
        try? PrivateStorage.ensureDirectory(otherShared.root, mode: 0o700)
        let seeded = otherMade && (try? AssistantRegistry.write(AssistantRegistry.Document(version: 1, records: []), otherShared)) != nil
        let decoy = HostContractLab.Child([HostContractLab.selfPath, "daemon", "--all", "--extras-only"], environment: otherEnvironment)
        let decoyStarted = seeded && decoy.start() && HostContractLab.waitUntil(30) { decoy.text.contains("Briglia is running the other assistants.") }
        let decoyArguments = SupervisorScan.arguments(of: decoy.pid)
        // This installation's lock file is there (nobody holds it), so the
        // status looks at the other installation's supervisor and its locks.
        let localLock = HostContractRoles.supervisorLock.path
        if !FileManager.default.fileExists(atPath: localLock) {
            FileManager.default.createFile(atPath: localLock, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        let statusWithDecoy = HostStoredState.supervisorRunning()
        log.check("SV9 another installation's supervisor (the same user and program, its data under another XDG_DATA_HOME) is not this installation's: the status says no supervisor runs",
                  decoyStarted && statusWithDecoy.value == false, "\(decoyStarted) \(statusWithDecoy) \(decoy.text.suffix(300))")
        for (mode, hosted) in [("restart", true), ("upgrade", true), ("restart", false), ("released", false)] {
            let tag = mode + (hosted ? "-app" : "")
            let reportURL = URL(fileURLWithPath: shared.path + "-report-\(tag)")
            let stopFile = HostContractRoles.labTemporary + "/stop-\(mark)-\(tag)"
            // The upgrade's folder for the next program: made here,
            // exclusively, and removed only by this group.
            let nextFolder = HostContractRoles.labTemporary + "/next-\(UUID().uuidString.prefix(8))"
            let nextMade = mode == "upgrade" && mkdir(nextFolder, 0o700) == 0
            var environment = HostContractLab.childEnvironment(experimental.merging(["BRIGLIA_HOST_CONTRACT_REPORT": reportURL.path,
                                                                                     HostContractRoles.markKey: mark,
                                                                                     "BRIGLIA_TEST_SUPERVISOR_STOP_FILE": stopFile,
                                                                                     HostContractRoles.nextFolderKey: nextMade ? nextFolder : ""]) { $1 })
            if hosted {
                environment[HostContext.hostKey] = "mac-app/1"
                environment[HostContext.nonceKey] = "sup-nonce-\(tag)"
            }
            let assistant = HostContractLab.Child([HostContractLab.selfPath, "__host-contract-selftest", "--role", "assistant", mode],
                                                  environment: environment)
            guard assistant.start() else {
                log.check("SV0 the stand-in assistant starts (\(tag))", false)
                continue
            }
            // Before the exec: the supervisor, its assistant and the leftover.
            var before: [String: Any] = [:]
            _ = HostContractLab.waitUntil(90) {
                before = HostContractLab.json(reportURL) ?? [:]
                return !before.isEmpty || !assistant.process.isRunning
            }
            let supervisor = Int32(before["supervisor"] as? Int ?? 0), member = Int32(before["member"] as? Int ?? 0)
            let leftover = Int32(before["leftover"] as? Int ?? 0), target = before["target"] as? String ?? ""
            // The daemon the exec made answers: its entry ran the clean-up first.
            let status = HostContractDaemon.ready(assistant, 90)
            usleep(500_000)
            let table = LeftoverChildSweep.snapshot()
            let supervisorEntry = table?.first { $0.pid == supervisor && !$0.zombie }
            let supervisorAlive = supervisor > 1 && !LeftoverChildSweep.isGone(supervisor, table: table)
            let memberAlive = member > 1 && !LeftoverChildSweep.isGone(member, table: table) && memberPid(members) == member
            let leftoverEnded = leftover > 1 && LeftoverChildSweep.isGone(leftover, table: table)
            let sameProcess = status?["pid"] as? Int == Int(assistant.pid) && assistant.process.isRunning
            let ranTarget = SupervisorScan.arguments(of: assistant.pid)?.first == target && !target.isEmpty
            // It is our own runner, and nobody who runs the first assistant too.
            let told = status?["assistants"] as? [String: Any]
            let ownRunner = told?["own_runner"] as? Bool, statusSupervisor = told?["supervisor"] as? Bool
            let detail = "same=\(sameProcess) target=\(ranTarget) leftoverEnded=\(leftoverEnded) supervisorAlive=\(supervisorAlive) "
                + "parent=\(String(describing: supervisorEntry?.ppid)) memberAlive=\(memberAlive) ownRunner=\(String(describing: ownRunner)) statusSupervisor=\(String(describing: statusSupervisor)) "
                + "before=\(before) member now=\(String(describing: memberPid(members)))\n\(assistant.text.suffix(500))"
            switch mode {
            case "released":
                log.check("SV1 control, a supervisor started as the released version starts it (a direct child of the assistant through the setsid trampoline): the restart clean-up, unchanged, ends it and its assistant, as v0.2.75 does",
                          sameProcess && leftoverEnded && supervisor > 1 && !supervisorAlive && member > 1 && memberPid(members) == nil, detail)
            default:
                let id = mode == "upgrade" ? "SV5" : (hosted ? "SV3" : "SV8")
                let what = mode == "upgrade" ? "/upgrade (the next program, at another path), under the app"
                    : (hosted ? "/restart under the app" : "/restart without the app")
                log.check("\(id) \(what): the supervisor started as the assistants page's Start does, and its assistant, keep running through the default assistant's in-place exec (the same processes; the supervisor's parent is not the assistant; the assistant's lease still held), while the old image's leftover is ended (the released clean-up ran)",
                          sameProcess && ranTarget && leftoverEnded && supervisorAlive && supervisorEntry.map { $0.ppid != assistant.pid } == true
                          && memberAlive && ownRunner == true && statusSupervisor == false, detail)
                if mode == "restart" && hosted {
                    log.check("SV4 the independent supervisor and its assistant inherit none of the host and instance variables",
                              before["supervisor_environment_clean"] as? Bool == true && before["member_environment_clean"] as? Bool == true, "\(before)")
                }
            }
            // The lab's own clean-up: the daemon, then the supervisor (which
            // stops its assistant), each the lab's to end.
            if assistant.process.isRunning { kill(assistant.pid, SIGTERM) }
            if assistant.wait(40) == nil { log.check("SV0 the daemon of the exec (\(tag)) ends on SIGTERM", false, String(assistant.text.suffix(400))) }
            if !stop(members: members, mark: mark, stopFile: stopFile) {
                log.check("SV0 the lab's supervisor (\(tag)) stops on its stop file with its assistant", false)
            }
            if nextMade { try? FileManager.default.removeItem(atPath: nextFolder) }
            try? FileManager.default.removeItem(at: reportURL)
        }
        log.check("SV10 the lab's clean-ups end only what this run started: the other installation's supervisor, of the same program, started the same way, still runs after every clean-up of the group",
                  decoyStarted && decoy.process.isRunning && SupervisorScan.arguments(of: decoy.pid) == decoyArguments,
                  "\(decoy.process.isRunning) \(decoy.text.suffix(300))")
        // The other installation's supervisor, ended through its own stop
        // file (no signal): nothing of it is left. One that does not end is
        // reported, not signalled.
        if otherMade { FileManager.default.createFile(atPath: otherStop, contents: Data()) }
        let decoyEnded = HostContractLab.waitUntil(40) { !decoy.process.isRunning }
        let leftOfDecoy = HostContractRoles.processesCarrying(otherMark)
        log.check("SV11 the other installation's supervisor ends on its stop file and leaves nothing of its own running (its registry is empty: it started no assistant)",
                  decoyStarted && decoyEnded && leftOfDecoy == [], "\(decoyEnded) \(String(describing: leftOfDecoy)) \(decoy.text.suffix(300))")
        if otherMade && decoyEnded { try? FileManager.default.removeItem(atPath: otherRoot) }
        HostContractRound6.supervisorLock(log)
    }

    /// Ends the lab's supervisor and its assistant: the supervisor's stop
    /// file is created (the development seam: it stops its assistants, then
    /// exits, as on a SIGTERM), and the lab waits for both to be gone. No
    /// process is signalled. true: both ended; false: they did not end in
    /// time (the group then fails, and what is left is named in the log,
    /// not signalled).
    private static func stop(members: URL, mark: String, stopFile: String) -> Bool {
        let supervisor = { HostContractRoles.supervisorByArguments(mark: mark) }
        FileManager.default.createFile(atPath: stopFile, contents: Data())
        defer { unlink(stopFile) }
        let ended = HostContractLab.waitUntil(40) { supervisor() == nil && memberPid(members) == nil }
        if !ended {
            print("✖ the lab's supervisor did not stop on its stop file; left running (not signalled): \(String(describing: HostContractRoles.processesCarrying(mark)))")
            return false
        }
        _ = HostContractLab.waitUntil(10) { ProfileFileLock.probe(HostContractRoles.supervisorLock) == .dead }
        return true
    }
}

/// Stand-in roles for the lab's child processes.
enum HostContractRoles {
    static func run(_ role: String, _ arguments: [String]) async {
        switch role {
        case "assistant": assistant(arguments.first ?? "restart")
        case "update-exec": updateExec(arguments.first ?? "ok")
        case "update-default":
            HostContext.adopt(headless: true)
            let exe = UpgradeService.executableURL
            let paths = UpgradeBarrier.Paths(root: exe.deletingLastPathComponent())
            guard arguments.count == 2, arguments[1] == exe.path, HostContext.isHosted,
                  paths.root.path == StoragePaths.dataRoot.appendingPathComponent("disposable-launch").resolvingSymlinksInPath().path,
                  let pair = UpgradeBarrier.identity(binary: exe, bundle: paths.root.appendingPathComponent(BundleCheck.bundleName)),
                  pair.bundleHash != "absent" else { Foundation.exit(2) }
            let installed = UpgradeBarrier.Installed(version: "9.9.9", sequence: ReleaseSequence.compiled + 1,
                executable: exe.path, binarySHA256: pair.binarySHA256, bundleHash: pair.bundleHash)
            do { try UpgradeBarrier.writeFile(installed, to: paths.installed) } catch { Foundation.exit(2) }
            let before = HostContext.instanceID
            UpgradeBarrier.reexecIfOlder(paths) { path, _ in
                guard path == arguments[1] else { Foundation.exit(3) }
                guard arguments[0] == "ok" else { errno = ENOENT; return }
                let next = HostContext.read(environment: ProcessInfo.processInfo.environment, pid: getpid(), headless: true)
                Foundation.exit(next.instanceID == before && next.image == 2 && next.hostValue != nil ? 0 : 3)
            }
            Foundation.exit(3)
        case "cdhash": HostContractResponder.childRole()
        #if os(macOS)
        case "developer-tools": await HostContractDeveloperTools.childRole()
        #endif
        case "stderr-fact": stderrFact(spawn: arguments.first == "spawn")
        case "hold-lease":
            // Another process on the instance lease, until its input closes.
            guard case .success(let lease) = InstanceLease.acquire(label: "daemon") else { Foundation.exit(1) }
            while readLine() != nil {}
            lease.release()
            Foundation.exit(0)
        default: Foundation.exit(64)
        }
    }

    /// (0.2.80) One JSON line: whether descriptor 2 was closed at this
    /// process's start (`AdaCLI.stderrWasClosedAtStart`) and whether the
    /// variable is in its environment now; with `spawn`, the same for a
    /// child of this process given a working stderr (a pipe) and this
    /// process's current environment.
    static func stderrFact(spawn: Bool) -> Never {
        var report: [String: Any] = ["was_closed": AdaCLI.stderrWasClosedAtStart, "env": getenv(AdaCLI.stderrWasClosedKey) != nil]
        if spawn {
            let child = Process()
            child.executableURL = UpgradeService.executableURL
            child.arguments = ["__host-contract-selftest", "--role", "stderr-fact"]
            let out = Pipe(), err = Pipe()
            child.standardOutput = out
            child.standardError = err
            child.standardInput = FileHandle.nullDevice
            if (try? child.run()) != nil {
                let data = out.fileHandleForReading.readDataToEndOfFile()
                child.waitUntilExit()
                report["child"] = (try? JSONSerialization.jsonObject(with: data)) ?? NSNull()
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])) ?? Data("{}".utf8)
        FileHandle.standardOutput.write(data + Data("\n".utf8))
        exit(0)
    }

    static var reportPath: String { ProcessInfo.processInfo.environment["BRIGLIA_HOST_CONTRACT_REPORT"] ?? "/dev/null" }

    /// The group's own temporary folder (inside its private roots).
    static var labTemporary: String { ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory() }

    static var supervisorLock: URL { AssistantRegistry.Paths.live.root.appendingPathComponent("supervisor.lock") }

    /// Starts `argv` (the program by its absolute path first) in the process
    /// group `group` (0: a new group led by the child), with `environment`.
    static func spawnInGroup(_ argv: [String], group: pid_t, environment: [String: String]) -> pid_t? {
        #if os(Linux)
        var attr = posix_spawnattr_t()
        #else
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setpgroup(&attr, group)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK))
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        var cenv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cenv.append(nil)
        defer { for pointer in cargs { free(pointer) }; for pointer in cenv { free(pointer) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, argv[0], nil, &attr, cargs, cenv) == 0 else { return nil }
        return pid
    }

    /// The lab's supervisor, once it holds its lock: the process that runs
    /// this binary as `daemon --all` (not the trampoline above it, if that
    /// stayed).
    static func labSupervisor() -> Int32? {
        guard ProfileFileLock.probe(supervisorLock) == .live, let table = LeftoverChildSweep.snapshot() else { return nil }
        for entry in table where !entry.zombie {
            guard let words = SupervisorScan.arguments(of: entry.pid), words.count >= 3, words[0] == HostContractLab.selfPath,
                  words[1] == "daemon", words.contains("--all") else { continue }
            return entry.pid
        }
        return nil
    }

    /// The variable that marks the processes one run of the lab starts.
    static let markKey = "BRIGLIA_HOST_CONTRACT_RUN"
    /// The folder (made by the group) where the upgrade's next program goes.
    static let nextFolderKey = "BRIGLIA_HOST_CONTRACT_NEXT_FOLDER"

    /// Whether the process was started with this run's mark.
    static func carriesMark(_ pid: Int32, _ mark: String) -> Bool {
        startEnvironment(of: pid)?[markKey] == mark
    }

    /// The live processes of this binary that were started with `mark`; nil
    /// when the table cannot be read.
    static func processesCarrying(_ mark: String) -> [Int32]? {
        guard let table = LeftoverChildSweep.snapshot() else { return nil }
        return table.filter { !$0.zombie && SupervisorScan.arguments(of: $0.pid)?.first == HostContractLab.selfPath && carriesMark($0.pid, mark) }
            .map(\.pid).sorted()
    }

    /// The environment a process was started with; nil when it cannot be
    /// read here (or is empty). Spawn-free: the strings after the arguments
    /// in `KERN_PROCARGS2` on macOS, `/proc/<pid>/environ` on Linux.
    static func startEnvironment(of pid: Int32) -> [String: String]? {
        var entries: [String] = []
        #if os(Linux)
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/environ"), !data.isEmpty else { return nil }
        entries = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #else
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let count = Int(data.withUnsafeBytes { $0.load(as: Int32.self) })
        guard count > 0 else { return nil }
        var i = MemoryLayout<Int32>.size
        while i < size && data[i] != 0 { i += 1 }          // the executable's path
        while i < size && data[i] == 0 { i += 1 }          // padding
        var skipped = 0
        while skipped < count && i < size {                // the arguments
            while i < size && data[i] != 0 { i += 1 }
            i += 1
            skipped += 1
        }
        while i < size {                                   // the environment
            var j = i
            while j < size && data[j] != 0 { j += 1 }
            if j == i { break }
            entries.append(String(decoding: data[i..<j], as: UTF8.self))
            i = j + 1
        }
        #endif
        var out: [String: String] = [:]
        for entry in entries {
            guard let equals = entry.firstIndex(of: "="), equals != entry.startIndex else { continue }
            let name = String(entry[..<equals])
            if out[name] == nil { out[name] = String(entry[entry.index(after: equals)...]) }
        }
        return out.isEmpty ? nil : out
    }

    /// The lab's supervisor by what it was started with (this binary as
    /// `daemon --all`, this run's mark in its environment), without a look
    /// at its lock.
    static func supervisorByArguments(mark: String) -> Int32? {
        guard let table = LeftoverChildSweep.snapshot() else { return nil }
        for entry in table where !entry.zombie {
            guard let words = SupervisorScan.arguments(of: entry.pid), words.count >= 3, words[0] == HostContractLab.selfPath,
                  words[1] == "daemon", words.contains("--all"), carriesMark(entry.pid, mark) else { continue }
            return entry.pid
        }
        return nil
    }

    /// A daemon's entry that finds a newer installed release (a made-up
    /// one): `reexecIfOlder` as the member entry calls it. `ok`: the exec
    /// is caught and what the next image would read is reported. `fail`:
    /// the exec fails.
    private static func updateExec(_ mode: String) {
        // (The report's path is read before the entry takes the variables.)
        let report = reportPath
        HostContext.adopt(headless: true)       // as `daemon` does, before the member entry
        StoragePaths.ensureRoots()
        let root = StoragePaths.dataRoot.appendingPathComponent("update-exec-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("briglia-next")
        try? Data("the next image".utf8).write(to: binary)
        let paths = UpgradeBarrier.Paths(root: root)
        let installed = UpgradeBarrier.Installed(version: "9.9.9", sequence: ReleaseSequence.compiled + 1, executable: binary.path,
                                                 binarySHA256: UpgradeBarrier.sha256(file: binary) ?? "", bundleHash: "absent")
        try? UpgradeBarrier.encoder().encode(installed).write(to: paths.installed)
        let before = HostContext.instanceID
        // The disposable launch selects its own installation independently
        // of installed.json. Even a valid newer pair elsewhere cannot win.
        guard let other = try? UpgradeIntentSelftest.Fixture.pair(root.appendingPathComponent("other"),
                                                                 sequence: installed.sequence + 1, version: "10.0.0"),
              let pair = UpgradeBarrier.identity(binary: other.binary, bundle: other.bundle),
              UpgradeBarrier.releaseIdentity(of: other.binary)?.sequence == other.sequence,
              UpgradeJournal.probeInstalled(other.binary, barrierId: "") else { Foundation.exit(2) }
        let foreign = UpgradeBarrier.Installed(version: other.version, sequence: other.sequence, executable: other.binary.path,
                                               binarySHA256: pair.binarySHA256, bundleHash: pair.bundleHash)
        try? UpgradeBarrier.encoder().encode(foreign).write(to: paths.installed)
        guard UpgradeBarrier.validatedInstalled(paths, executable: other.binary) == foreign else { Foundation.exit(2) }
        UpgradeBarrier.reexecIfOlder(paths, executable: binary) { _, _ in Foundation.exit(3) }
        try? UpgradeBarrier.encoder().encode(installed).write(to: paths.installed)
        UpgradeBarrier.reexecIfOlder(paths, runningSequence: ReleaseSequence.compiled, executable: binary) { path, _ in
            guard mode == "ok" else { errno = ENOENT; return }
            let next = HostContext.read(environment: ProcessInfo.processInfo.environment, pid: getpid(), headless: true)
            let object: [String: Any] = [
                "path": path, "instance_before": before, "instance": next.instanceID, "image": next.image,
                "hosted": next.hostValue != nil && !next.inherited && !next.supervised,
                "record": HostContractLab.json(HostFiles.exit)?["reason"] ?? NSNull(),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: object) { try? data.write(to: URL(fileURLWithPath: report)) }
            try? FileManager.default.removeItem(at: root)
            Foundation.exit(0)
        }
        // Returned: the made-up release was not taken as installed.
        Foundation.exit(3)
    }

    /// The stand-in default assistant: a leftover child of its own (as a
    /// tool or a server the old image did not end), and the supervisor for
    /// the other assistant, started as the assistants page's Start does (for
    /// the control, as the released version did: a direct child through the
    /// setsid trampoline, with this process's whole environment). Once the
    /// supervisor holds its lock and its assistant runs, the facts go to the
    /// report and this process replaces itself with a real `daemon`: the
    /// same program (`/restart`), or the next one at another path
    /// (`/upgrade`).
    private static func assistant(_ mode: String) {
        // (The report's path is read before the entry takes the variables.)
        let report = reportPath
        HostContext.adopt(headless: true)
        AssistantControl.executableOverride = HostContractLab.selfPath
        let paths = AssistantRegistry.Paths.live
        var environment = ProcessInfo.processInfo.environment
        environment[AssistantProfile.experimentalKey] = "1"
        guard let leftover = spawnInGroup(["/bin/sleep", "120"], group: 0, environment: environment) else {
            print("✖ the lab could not start the leftover"); Foundation.exit(1)
        }
        if mode == "released" {
            do { try AssistantControl.setAutostart(HostContractSupervisor.extra, true, registryPaths: paths) } catch {
                print("✖ \(error)"); Foundation.exit(1)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: HostContractLab.selfPath)
            p.arguments = ["__setsid-exec", "--", HostContractLab.selfPath, "daemon", "--all", "--extras-only"]
            environment.removeValue(forKey: AssistantProfile.environmentKey)
            p.environment = environment
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { Foundation.exit(1) }
        } else {
            // On a thread of its own: a start that does not return (one that
            // waits on a supervisor that stayed its child) must still let this
            // stand-in reach its exec, so the verdict is on record.
            Thread.detachNewThread {
                do {
                    #if os(macOS)
                    _ = try AssistantControl.start(HostContractSupervisor.extra, registryPaths: paths)
                    #else
                    // (Linux's Start enables a service; the supervisor is started the same way.)
                    try AssistantControl.setAutostart(HostContractSupervisor.extra, true, registryPaths: paths)
                    try AssistantControl.spawnSupervisor(registryPaths: paths)
                    #endif
                } catch { print("✖ \(error)") }
            }
        }
        let members = MemberLeases.extraDirectory(HostContractSupervisor.extra, generation: HostContractSupervisor.generation() ?? "")
        let mark = ProcessInfo.processInfo.environment[markKey] ?? "(no mark)"
        var supervisor: Int32 = 0, member: Int32 = 0
        // (Found by what it was started with, never by a look at its lock: a
        // look can make a supervisor that starts at that instant refuse. Its
        // assistant runs only once it holds the lock.)
        _ = HostContractLab.waitUntil(60) {
            supervisor = supervisorByArguments(mark: mark) ?? 0
            member = HostContractSupervisor.memberPid(members).flatMap { carriesMark($0, mark) ? $0 : nil } ?? 0
            return supervisor > 1 && member > 1
        }
        guard supervisor > 1, member > 1 else {
            print("✖ no supervisor with its assistant (supervisor \(supervisor), assistant \(member))"); Foundation.exit(1)
        }
        var target = HostContractLab.selfPath
        if mode == "upgrade" {
            // The next program: this binary at another path, under the same
            // private name, its resources beside it.
            let source = URL(fileURLWithPath: HostContractLab.selfPath).resolvingSymlinksInPath()
            guard let folder = ProcessInfo.processInfo.environment[nextFolderKey], !folder.isEmpty else {
                print("✖ the lab gave no folder for the next program"); Foundation.exit(1)
            }
            let next = URL(fileURLWithPath: folder, isDirectory: true)
            let linked = next.appendingPathComponent(URL(fileURLWithPath: HostContractLab.selfPath).lastPathComponent)
            if link(source.path, linked.path) != 0 { try? FileManager.default.copyItem(at: source, to: linked) }
            SelftestBundle.linkBeside(linked, source: source)
            target = linked.path
        }
        let facts: [String: Any] = [
            "assistant": Int(getpid()), "supervisor": Int(supervisor), "member": Int(member), "leftover": Int(leftover), "target": target,
            "supervisor_environment_clean": environmentClean(of: supervisor), "member_environment_clean": environmentClean(of: member),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: facts) { try? data.write(to: URL(fileURLWithPath: report)) }
        HostContext.prepareForReexec()
        // Typed first: Swift 6.1 infers a bare literal from strdup's pointer parameter and rejects the Strings.
        let words: [String] = [target, "daemon"]
        var cargs: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) }
        cargs.append(nil)
        execv(target, cargs)
        Foundation.exit(127)
    }

    /// Whether the process's start environment carries none of the host and
    /// instance variables (nil: it cannot be read here).
    static func environmentClean(of pid: Int32) -> Any {
        #if os(macOS)
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return NSNull() }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return NSNull() }
        let text = String(decoding: buffer.prefix(size).map { $0 == 0 ? UInt8(10) : $0 }, as: UTF8.self)
        return !HostContext.allKeys.contains { text.contains("\n\($0)=") }
        #else
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/environ") else { return NSNull() }
        let text = "\n" + String(decoding: data.map { $0 == 0 ? UInt8(10) : $0 }, as: UTF8.self)
        return !HostContext.allKeys.contains { text.contains("\n\($0)=") }
        #endif
    }
}
