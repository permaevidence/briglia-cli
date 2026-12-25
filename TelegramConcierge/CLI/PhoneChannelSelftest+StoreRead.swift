import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PhoneChannelSelftest {
    static func mainStoreReadArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainStoreReadGroup], by: LinkText.same)
    }

    static func mainStoreRead(_ log: TransportLog) async throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("PSR01 private direct invocation only",
            mainStoreReadArguments(args, image: image, environment: env) &&
            !mainStoreReadArguments(args + ["--child"], image: image, environment: env) &&
            !mainStoreReadArguments(args, image: image, environment: [:]) &&
            !mainStoreReadArguments(["/tmp/briglia"] + args.dropFirst(), image: "/tmp/briglia", environment: env) &&
            !groups.contains(mainStoreReadGroup))
        let home = try operationFixtureBase().appendingPathComponent("store-read-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try SelftestFolders.use(home)
        try await StoreReadControls.operations(log, home)
        try StoreReadControls.settings(log)
    }
}

private enum StoreReadControls {
    typealias Activation = PhoneOperationActivation
    typealias Store = PhoneOperationStore
    typealias Pending = SettingsPendingStore
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown

    // A separate open, never a conversion of the descriptor under test.
    static func available(_ path: URL, _ mode: Int32) throws -> Bool {
        let fd = open(path.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Denied() }
        defer { close(fd) }
        if flock(fd, mode | LOCK_NB) == 0 { return true }
        guard errno == EWOULDBLOCK else { throw Denied() }
        return false
    }

    static func stamps(_ paths: [URL]) throws -> [String] {
        try paths.map {
            guard let info = try File.info($0), let bytes = try File.read($0) else { throw Denied() }
            return PhonePublicIdentity.fileStamp(info) + RuntimeFS.sha256(bytes)
        }
    }

    static func operations(_ log: TransportLog, _ home: URL) async throws {
        let root = home.appendingPathComponent("ledger")
        let config = home.appendingPathComponent("installation")
        let extra = home.appendingPathComponent("extra")
        let machine = root.appendingPathComponent("machine")
        let mutex = machine.appendingPathComponent(Store.mutex)
        let seal = config.appendingPathComponent(Store.installation)
        let witness = root.appendingPathComponent(Store.confirmed)
        let folder = machine.appendingPathComponent(Store.folder)
        let index = folder.appendingPathComponent(Store.index)
        for dir in [machine.appendingPathComponent("upgrade"), config, extra] {
            try PrivateStorage.ensureDirectory(dir)
        }
        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let pairs = Data("""
        {"v":1,"wipe":2,"pairings":4,"retired":[],"devices":[
        {"key":"\(phone.hex)","paired":5,"name":"Phone","pairing":4,
        "counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2}]}
        """.utf8)
        for dir in [root, extra] { try File.write(pairs, dir.appendingPathComponent(LinkFile.pairings.rawValue)) }
        func caller() -> PhoneRequestContext {
            .init(device: phone, requestID: "read", pairingGeneration: 4, wipeGeneration: 2, validity: PhoneRequestValidity())
        }
        func source(_ context: PhoneRequestContext, local: URL? = nil,
                    owner: @escaping @Sendable () throws -> Void = {}) throws -> Activation {
            try Activation.fixture(root: root, configuration: config, local: local ?? root, computer: computer,
                                   context: context, checkpoint: { _ in }, owner: owner)
        }
        let context = caller()
        let main = try source(context)
        let picker = try source(caller(), local: extra)
        let legacy = try ControlMessage(content: #"{"t":"state_get","id":"read","sections":["assistants"]}"#)
        let missing: Void? = try? await main.reopen()
        log.check("PSR02 legacy inquiry and unprepared reads leave no installation",
            try !Activation.optedIn(legacy, context) && missing == nil && File.info(seal) == nil &&
                File.info(mutex) == nil && !FileManager.default.fileExists(atPath: folder.path))
        try await main.prepare()
        let ready = try Data(contentsOf: seal)
        let directory = try await main.reopenDirectory(expectedSeal: ready)
        log.check("PSR03 first preparation publishes a verifiable seal",
            try Store.isReady(ready) && !Activation.needsPreparation(in: config) &&
                main.verifiedReadySeal() == ready)

        let target = try AssistantIdentity(id: "default", generation: "ac000001-1234-4567-8123-456789abcdef", key: computer)
        let pick = try AssistantOperation(operationID: "selection", computer: computer, target: target, revision: nil,
            action: .pick(.init(basis: String(repeating: "a", count: 64),
                                selection: .init(provider: "openai", model: "sample", effort: .high))))
        let opened = try await main.reopen(pick)
        let key = PhoneEnrollmentKey(caller: phone, pairing: 4, computer: computer, operationID: pick.operationID,
                                     contents: Data(pick.json.encoded().utf8))
        let binding = try PhoneOperationGuard.Binding(key, computer: computer)
        let page = folder.appendingPathComponent(String(binding.slot.prefix(2)) + ".json")
        func reserve() throws {
            try opened.store.update(binding.slot, current: { true }) { saved -> (Void, Store.Entry?) in
                guard saved == nil else { throw Denied() }
                return ((), .init(slot: binding.slot, body: binding.body, scope: binding.body, state: .journal))
            }
        }
        let initial = try stamps([seal, mutex, index, witness])
        do {
            let other = try File.lock(mutex)
            defer { other.release() }
            try directory.check(directorySeal: ready)
            try await picker.reopen(expectedSeal: ready)
            let reopened = try await main.reopenDirectory(expectedSeal: ready)
            try reopened.check()
            log.check("PSR04 main directory and extra picker coexist with a reader", try MainIdentity.named(other))
            var called = false
            let callback: Void? = try? main.withStore(preparing: false) { _, _ in called = true }
            let numbered = try? await main.reopen(pick)
            let prepared: Void? = try? await main.prepare()
            log.check("PSR05 a reader excludes callbacks, numbered admission and preparation",
                callback == nil && !called && numbered == nil && prepared == nil)
            log.check("PSR06 a reader prevents a real reservation before any page or index write",
                try (try? reserve()) == nil && File.info(page) == nil && stamps([seal, mutex, index, witness]) == initial)
        }
        try reserve()
        try directory.check(directorySeal: ready)
        log.check("PSR07 release admits exactly one reservation and the directory sees the occupied page",
            try File.info(page) != nil && stamps([seal, mutex, index, witness]) != initial && (try? reserve()) == nil)

        let files = [seal, mutex, index, witness, page]
        let occupied = try stamps(files)
        let pending = TransportFlag()
        // The last owner check is inside the real reader. Earlier owner
        // checks run before the ledger lock and must not satisfy this case.
        let observed = try source(caller()) {
            if try !available(mutex, LOCK_EX) {
                guard try available(mutex, LOCK_SH), try picker.verifiedReadySeal(expected: ready) == ready
                else { throw Denied() }
                pending.turnOff()
            }
        }
        log.check("PSR08 two independent inspectors overlap through the final owner check",
            try observed.verifiedReadySeal(directorySeal: ready) == ready && !pending.isOn)
        let result: Int? = try main.withStore(preparing: false) { _, actual -> Int? in
            guard actual == ready, try !available(mutex, LOCK_SH) else { throw Denied() }
            return nil
        }
        log.check("PSR09 ordinary store callbacks retain exclusive ownership and optional results", result == nil)
        do {
            let writer = try File.lock(mutex, exclusive: true)
            defer { writer.release() }
            let blocked: Void? = try? await picker.reopen(expectedSeal: ready)
            log.check("PSR10 a writer excludes both directory and picker verification",
                blocked == nil && (try? directory.check(directorySeal: ready)) == nil)
        }
        try await picker.reopen(expectedSeal: ready)
        try directory.check(directorySeal: ready)
        log.check("PSR11 successful and refused inspections preserve file identities and bytes",
            try stamps(files) == occupied && available(mutex, LOCK_EX))
        let wrong = ready + Data([0])
        let wrongDirectory = try? await main.reopenDirectory(expectedSeal: wrong)
        let wrongPicker: Void? = try? await picker.reopen(expectedSeal: wrong)
        log.check("PSR12 neither inspector accepts a foreign seal", wrongDirectory == nil && wrongPicker == nil)
        let stale = caller()
        let revoked = try source(stale) {
            if try !available(mutex, LOCK_EX) { stale.validity.revoke() }
        }
        log.check("PSR13 revocation at final owner verification denies the result and releases the reader",
            try (try? revoked.verifiedReadySeal()) == nil && !stale.validity.isValid && available(mutex, LOCK_EX))
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { try await main.reopen(expectedSeal: ready); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        log.check("PSR14 cancellation cannot return a ready seal", cancelled)
        let bad = Data("damaged".utf8)
        let bytes = try Data(contentsOf: page)
        try File.write(bad, page)
        log.check("PSR15 a corrupt occupied page blocks directory publication without repair",
            try (try? directory.check(directorySeal: ready)) == nil && File.read(page) == bad)
        try File.write(bytes, page)
        let saved = try Data(contentsOf: index)
        try File.write(bad, index)
        log.check("PSR16 malformed index blocks both reads without recovery",
            try (try? picker.verifiedReadySeal()) == nil && (try? directory.check()) == nil && File.read(index) == bad)
        try File.write(saved, index)
        let head = try Data(contentsOf: witness)
        // A single outstanding advance is readable for picker checks,
        // but only the exclusive numbered path may repair its witness.
        guard let parent = try Store.decode(saved).arrayValue?.first?.stringValue else { throw Denied() }
        try File.write(Data(parent.utf8), witness)
        let advancing = try stamps(files)
        let unconfirmed = try picker.verifiedReadySeal(expected: ready) == ready &&
            (try? directory.check(directorySeal: ready)) == nil && stamps(files) == advancing
        try File.write(bad, witness)
        log.check("PSR17 neither pending nor invalid high-water evidence is repaired",
            try unconfirmed && (try? directory.check(directorySeal: ready)) == nil &&
                (try? picker.verifiedReadySeal()) == nil && File.read(witness) == bad)
        try File.write(head, witness)
        guard chmod(index.path, 0o644) == 0 else { throw Denied() }
        let denied = (try? picker.verifiedReadySeal()) == nil
        guard chmod(index.path, 0o600) == 0 else { throw Denied() }
        try directory.check(directorySeal: ready)
        log.check("PSR18 private permissions remain required and restoration permits a fresh read",
            try denied && picker.verifiedReadySeal(expected: ready) == ready)

        func passing() -> Bool {
            do { try main.withStore(preparing: false) { _, _ in }; return false }
            catch { return AssistantChanges.passing(error) }
        }
        let reader = try File.lock(mutex)
        let busy = passing()
        let fd = reader.fd
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { _ = flock(fd, LOCK_UN) }
        let waited = try? await main.reopen(pick)
        reader.release()
        guard chmod(mutex.path, 0o644) == 0 else { throw Denied() }
        let unusable = passing()
        guard chmod(mutex.path, 0o600) == 0 else { throw Denied() }
        log.check("PSR18a a numbered selection waits out a reader but not an unusable lock",
            busy && waited != nil && !unusable)
    }

    static func settings(_ log: TransportLog) throws {
        let lock = Pending.lockURL
        let file = Pending.url
        let fm = FileManager.default
        func idle() -> Bool { (try? Pending.checkIdleMainIdentity()) != nil }
        func refusedMaintenance() -> Bool {
            var entered = false
            let result: Void? = try? Pending.withIdleMainIdentity { _ in entered = true }
            return result == nil && !entered
        }
        log.check("PSR19 ordinary and idle reads of absent settings create neither file",
            try idle() && Pending.read().isEmpty && File.info(file) == nil && File.info(lock) == nil)
        try PrivateStorage.ensureDirectory(StoragePaths.configRoot)
        var appeared = false
        try Pending.withIdleMainIdentity { validate in
            try validate()
            try File.write(Data(), lock)
            appeared = (try? validate()) == nil
        }
        log.check("PSR20 an absent lock appearing during maintenance invalidates the proof", appeared)
        try fm.removeItem(at: lock)
        log.check("PSR21 serialized first use still establishes only the lock",
            try Pending.serializedRead().isEmpty && File.info(lock) != nil && File.info(file) == nil)

        let at = Date(timeIntervalSince1970: 1)
        let settled = Pending.Result(ticket: "old", clientRequestId: nil, category: "ai", label: "fixture",
                                     state: "applied", message: nil, at: at)
        let excluded = try Pending.update { doc in
            doc.appendResult(settled)
            return try !available(lock, LOCK_SH)
        }
        log.check("PSR22 a real settings update excludes readers and a settled receipt is idle",
            try excluded && idle() && Pending.read().lastResults == [settled])
        let saved = try stamps([lock, file])
        do {
            let reader = try File.lock(lock)
            defer { reader.release() }
            // Check the production mode before making a blocking lookup
            // with an independent reader held, including on regression.
            log.check("PSR23 idle and serialized observations share a reader without rewriting either file",
                try Pending.Access.snapshot.fileMode == LOCK_SH && idle() && Pending.read().lastResults == [settled] &&
                    Pending.serializedRead().lastResults == [settled] && stamps([lock, file]) == saved)
            log.check("PSR24 another reader prevents maintenance from entering", refusedMaintenance())
        }
        do {
            let writer = try File.lock(lock, exclusive: true)
            defer { writer.release() }
            log.check("PSR25 another writer excludes idle checks and maintenance while ordinary reads retain their scope",
                try !idle() && refusedMaintenance() && Pending.read().lastResults == [settled] && stamps([lock, file]) == saved)
        }
        var exclusive = false
        try Pending.withIdleMainIdentity { validate in
            try validate()
            exclusive = try SettingsSupersede.maintenanceWrite && !available(lock, LOCK_SH)
            try validate()
        }
        log.check("PSR26 maintenance retains exclusive ownership and restores ordinary access on return",
            try exclusive && !SettingsSupersede.maintenanceWrite && idle() && available(lock, LOCK_EX))
        let original = try Data(contentsOf: file)
        var changed = false
        try Pending.withIdleMainIdentity { validate in
            try validate()
            try File.write(original, file)
            changed = (try? validate()) == nil
        }
        var replaced = false
        try Pending.withIdleMainIdentity { validate in
            try validate()
            try File.write(Data(), lock)
            replaced = (try? validate()) == nil
        }
        log.check("PSR27 replacing either named file invalidates maintenance even with identical bytes",
            changed && replaced && idle())
        try Pending.update { doc in
            doc.attempts["unfinished"] = .init(attempt: "unfinished", operation: "commit", category: "ai",
                clientRequestId: "test", label: "fixture", authEffect: false, secretsKeys: [], steps: ["intent"], startedAt: at)
        }
        let attempted = try stamps([lock, file])
        log.check("PSR28 an unsettled attempt denies both paths without recovery",
            try !idle() && refusedMaintenance() && stamps([lock, file]) == attempted)
        try Pending.update { doc in
            doc.attempts.removeAll()
            let change = PreparedChange(id: "change", origin: "setup-api", label: "fixture", epoch: 0)
            doc.slots["ai"] = .init(staged: .init(ticket: "waiting", change: change, stagedAt: at))
        }
        let staged = try stamps([lock, file])
        log.check("PSR29 a pending slot cannot be superseded by an idle check",
            try !idle() && refusedMaintenance() && Pending.serializedRead().stagedCategories == ["ai"] &&
                stamps([lock, file]) == staged)
        let damaged = Data("{".utf8)
        try File.write(damaged, file)
        let malformed = try !idle() && refusedMaintenance() && (try? Pending.read()) == nil && File.read(file) == damaged
        try File.write(try JSONEncoder().encode(Pending.Document()), file)
        try fm.removeItem(at: lock)
        log.check("PSR30 malformed settings and a document without its lock fail closed without repair",
            try malformed && !idle() && refusedMaintenance() && File.info(lock) == nil && Pending.read().isEmpty)

        // Use the store's actual acquisition decisions against a private
        // process lock. No live lock, test hook or timing assumption.
        let process = HostContext.LaunchLock()
        func admits(_ access: Pending.Access) -> Bool {
            guard (try? access.enter(process)) != nil else { return false }
            process.unlock()
            return true
        }
        try Pending.Access.snapshot.enter(process)
        let sharing = admits(.idle) && !admits(.maintenance)
        process.unlock()
        log.check("PSR31 an in-process snapshot admits another idle reader and excludes maintenance",
            sharing && Pending.Access.idle.fileMode == (LOCK_SH | LOCK_NB))
        try Pending.Access.maintenance.enter(process)
        let excludedIdle = !admits(.idle)
        process.unlock()
        log.check("PSR32 in-process maintenance excludes idle readers until release",
            excludedIdle && admits(.idle) && Pending.Access.maintenance.fileMode == (LOCK_EX | LOCK_NB))
    }
}
