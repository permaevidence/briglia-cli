import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    /// Real selected-profile processes, synthetic local keys, no Link
    /// service, runner, installation, model or external transport.
    func directoryObservationsSection() async throws {
        let paths = AssistantRegistry.Paths.live
        guard [paths.machine, paths.root, StoragePaths.configRoot, StoragePaths.dataRoot,
               AssistantProfile.extraConfigRoot("probe"), AssistantProfile.extraDataRoot("probe")].allSatisfy({
            $0.resolvingSymlinksInPath().path.contains(Stage4Selftest.rootPrefix)
        }), SoloPublication.enter() else { throw EnrollmentWait.owner }
        if AssistantProfile.isExtra { return try await observationExtra() }
        let restart = AssistantRegistry.exists()
        if restart {
            guard readLine() == "restart" else { throw EnrollmentWait.membership }
            MemberEntry.setTestMember(try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                                          sessionKind: "daemon", profile: AssistantProfile.defaultName))
        }
        unsetenv(AssistantProfile.experimentalKey)
        let terminal = HostContext.read(environment: [:], pid: getpid(), headless: true)
        HostContext.setForTesting(terminal)
        defer {
            HostContext.setForTesting(nil)
            setenv(AssistantProfile.experimentalKey, "1", 1)
        }
        let manager = ConversationManager()
        manager.isPolling = true
        manager.runMode = .full
        check("no discovery from a manager without a running main",
              (try? DirectoryObservations.Owner(manager)) == nil)
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { if lease.held { lease.release() } }
        manager.activateUpgradeWorker(lease, kind: "daemon")
        defer {
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }
        let owner = try DirectoryObservations.Owner(manager)
        if restart {
            let fresh = try owner.prepare().read()
            let expected = try LinkSecretKey(hex: String(repeating: "2", count: 64)).publicKey
            check("new main process reads stopped extra by generation", fresh.entries.count == 2 &&
                  fresh.entries[1].identity.generation == readLine() && fresh.entries[1].identity.key == expected &&
                  fresh.entries[1].state == .off)
            return
        }
        try KeychainHelper.save(key: ProviderProfiles.openaiModelKey, value: "private-fixture-model")
        let settings = HostStoredState.settingsFile
        let unkeyed = try Data(contentsOf: settings)
        var absent = false
        do { _ = try owner.prepare() } catch MachineDirectory.Failure.missingKey { absent = true }
        check("listing cannot install even the first key", absent && (try? Data(contentsOf: settings)) == unkeyed)
        for corrupt in ["{", #"{"x":"1","x":"2"}"#, #"{"phone_link_key":""}"#] {
            let bytes = Data(corrupt.utf8)
            try PrivateStorage.writeAtomically(bytes, to: settings, mode: 0o600)
            check("invalid main data is preserved", (try? owner.prepare()) == nil && (try? Data(contentsOf: settings)) == bytes)
        }
        try PrivateStorage.writeAtomically(unkeyed, to: settings, mode: 0o600)
        let keyA = String(repeating: "1", count: 64)
        let keyB = String(repeating: "2", count: 64)
        try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: keyA)
        let previous = try owner.prepare()
        let solo = try previous.read()
        manager.activeRunId = UUID()
        let busy = try previous.read()
        manager.activeRunId = nil
        check("upgraded solo uses actual turn ownership without changing coordination or revision",
              solo.canCreate && solo.entries.count == 1 && solo.entries[0].state == .free &&
              busy.entries[0].state == .working && busy.revision == solo.revision &&
              !CoordinationMode.active && !AssistantRegistry.exists())
        try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: keyB)
        let other = try owner.prepare().read()
        check("identical labels cannot alias two computer keys",
              other.name == solo.name && other.entries[0].name == solo.entries[0].name &&
              other.computer != solo.computer && (try? previous.read()) == nil)
        try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: keyA)
        let source = try owner.prepare()
        HostContext.setForTesting(HostContext.read(environment: [HostContext.hostKey: "1",
            HostContext.featuresKey: "unified_updates"], pid: getpid(), headless: true))
        let old = try source.read()
        HostContext.setForTesting(terminal)
        let intent = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "app", at: 1)
        try HostFiles.write(JSONEncoder().encode(intent), to: HostFiles.intent)
        let adopted = try source.read()
        HostContext.setForTesting(HostContext.read(environment: [HostContext.hostKey: "1",
            HostContext.featuresKey: "runner_v1,unified_updates"], pid: getpid(), headless: true))
        let hostLock = try PhonePrivateFile.lock(HostFiles.intentLock, exclusive: true, create: true)
        let blocked = DirectoryObservations.creation(managed: { _ in true })
        hostLock.release()
        let running = DirectoryObservations.creation(managed: { _ in true })
        let foreign = DirectoryObservations.creation(managed: { _ in false })
        let stopped = HostIntent.Record(desired: HostIntent.stopped, counter: 2, writer: "app", at: 2)
        try HostFiles.write(JSONEncoder().encode(stopped), to: HostFiles.intent)
        check("managed runner capability still needs live running intent", blocked == .unavailable &&
              running == .available && foreign == .unavailable && DirectoryObservations.creation(managed: { _ in true }) == .busy)
        try HostFiles.write(Data("{".utf8), to: HostFiles.intent)
        let damaged = DirectoryObservations.creation(managed: { _ in true })
        HostContext.setForTesting(terminal)
        let after = try source.read()
        try FileManager.default.removeItem(at: HostFiles.intent)
        try FileManager.default.removeItem(at: HostFiles.intentLock)
        check("an old app and a damaged intent under an app never authorize creation",
              old.reason == .updateHost && damaged == .unavailable)
        check("without the app Briglia creates assistants itself, whatever an app left here earlier",
              adopted.canCreate && after.canCreate)
        let view = try source.read()
        let access = AssistantLifecycle.Access(computer: view.computer, caller: .local(installation: "scratch", caller: "test")) {
            _, key in key == view.computer
        }
        var lifecycle = source.lifecycle()
        let homes = scratch("observation-homes")
        lifecycle.home = { homes.appendingPathComponent($0) }
        lifecycle.removal.disableUnit = { _ in }
        lifecycle.removal.removePreferences = { _ in }
        lifecycle.reconcile = {}
        let create = try AssistantOperation(operationID: "add", computer: view.computer, target: view.entries[0].identity,
                                             revision: view.revision, action: .create(name: "Work", character: .ginger, choice: nil))
        let created = try await lifecycle.apply(create, access: access)
        let added = try source.read()
        guard created.code == .applied, added.entries.count == 2 else { throw EnrollmentWait.membership }
        let extra = created.target
        check("the list carries what the user calls this computer", added.name == ComputerName.current)
        check("activation re-reads the new unkeyed extra without minting a key",
              added.entries[0].identity == solo.entries[0].identity && added.entries[1].identity == extra &&
              extra.key == nil && added.revision == view.revision + 1)
        let roster = try MachineDirectory().status()
        try neverStarted(DirectoryIdentity(profile: extra.id, generation: extra.generation, main: roster.members[0].generation,
                                           name: roster.members[1].name), source: source)
        let identity = try MachineDirectory.identityLock(paths, wait: 0)
        do {
            defer { identity.release() }
            try AssistantRegistry.withExclusiveAccess(paths) {
                UpgradeAuthority.publication.lock()
                defer { UpgradeAuthority.publication.unlock() }
                let sample = try source.inputs(roster)
                check("observation works under all publication locks", sample.observations.count == 2)
            }
        }
        let config = AssistantProfile.extraConfigRoot(extra.id)
        let evidence = config.appendingPathComponent(DirectoryIdentity.fileName)
        let first = try Data(contentsOf: evidence)
        let arguments = ["--profile", extra.id, "__stage4-selftest", "--child", "--only", "directory-observations"]
        func child(_ action: String) throws {
            let result = runChild(arguments, stdin: action + "\n", extra: [AssistantProfile.experimentalKey: "1"])
            guard result.status == 0 else { throw EnrollmentWait.runtime }
        }
        try child("refresh")
        try FileManager.default.removeItem(at: evidence)
        // After an update from 0.2.86 an extra that is off has no evidence.
        // That is no proof of anything, and no reason to hide the others.
        func unproven(_ key: LinkPublicKey?, in roster: MachineDirectory.Roster) throws -> Bool {
            let row = DirectoryIdentity(profile: extra.id, generation: roster.members[1].generation,
                                        main: roster.members[0].generation, name: roster.members[1].name)
            var held: [ProfileFileLock] = []
            defer { for lock in held { lock.release() } }
            do { _ = try row.resolve(holding: &held); return false } catch {}
            let seen = try source.inputs(roster).observations
            return seen.count == 2 && seen[0].identity == added.entries[0].identity && seen[1].identity.id == extra.id &&
                seen[1].identity.generation == row.generation && seen[1].identity.key == key && seen[1].state == .off
        }
        let unlisted = try source.read()
        check("offline legacy extra with no projection is listed as off and without a key",
              try unproven(nil, in: roster) && unlisted.entries.count == 2 && unlisted.entries[1].identity == extra &&
              unlisted.canCreate && unlisted.revision == added.revision && !FileManager.default.fileExists(atPath: evidence.path) &&
              registry()?.record(extra.id)?.generation == extra.generation)
        try child("refresh")
        let legacy = try source.read()
        check("only the selected generation can upgrade an unkeyed store", legacy.entries[1].identity == extra)
        try child("key")
        let keyed = try owner.prepare().read()
        let known = keyed.entries[1].identity
        let publicKey = try LinkSecretKey(hex: keyB).publicKey
        check("a stopped extra survives a fresh main reader", known.key == publicKey && keyed.entries[1].state == .off &&
              keyed.revision > legacy.revision)
        let saved = try Data(contentsOf: evidence)
        // Paired by itself under 0.2.86, and off since the update.
        try FileManager.default.removeItem(at: evidence)
        let paired = try source.read()
        check("an extra with no projection keeps the key its own phone knows", try unproven(publicKey, in: roster) &&
              paired == keyed && !FileManager.default.fileExists(atPath: evidence.path))
        try PrivateStorage.writeAtomically(saved, to: evidence, mode: 0o600)
        let text = String(decoding: saved, as: UTF8.self) + keyed.json.encoded()
        check("output and evidence contain only public facts",
              ![keyA, keyB, "private-fixture-model", config.path, homes.path, "secrets", "phone_link_key"].contains { text.contains($0) })
        // What the phones are told of comes from the same files, but only
        // what changed is read again.
        var watch = PhoneListWatch()
        func seen() -> PhoneListWatch.Row? { watch.look(main: keyed.computer)?.last }
        let resting = [seen(), seen(), seen()]
        check("a look at an unchanged assistant reads nothing again", watch.reads == 1 &&
              resting.allSatisfy { $0?.state == .off && $0?.key == publicKey })
        try liveObservation(arguments, source: source, expected: keyed, watch: &watch)
        #if os(macOS)
        try await backgroundWork(arguments, manager: manager, source: source, signal: AssistantProfile.extraDataRoot(extra.id).appendingPathComponent("directory-activity"), launch: terminal)
        #endif
        let gone = [seen(), seen()]
        check("the freed lock alone shows that an assistant ended", watch.reads == 3 && gone.allSatisfy { $0?.state == .off })
        let exited = try source.read()
        check("released activity leaves the same extra offline", exited.entries[1] == keyed.entries[1] &&
              exited.revision == keyed.revision)
        try ExtrasRunner.NotStarted.write([known.generation], paths)
        check("a look sees a failed start", seen()?.state == .failed)
        let failed = try source.read()
        check("an extra its runner could not start is not reported as merely off",
              failed.entries[1].state == .failed && failed.entries[1].identity == known && failed.revision == keyed.revision)
        let ended = ExtrasRunner.NotStarted(pid: getpid(), start: "ended", generations: [known.generation])
        try ExtrasRunner.directory(paths).replace(ExtrasRunner.NotStarted.file, with: JSONEncoder().encode(ended))
        check("a runner that is gone no longer vouches for a failed start", try source.read().entries[1].state == .off)
        try child("save")
        let refreshed = try source.read()
        check("unrelated owner save refreshes evidence without roster churn",
              refreshed.entries[1].identity == known && refreshed.revision == keyed.revision)
        let current = try Data(contentsOf: evidence)
        let physical = config.appendingPathComponent("secrets.json")
        let moved = config.appendingPathComponent("held-settings")
        try FileManager.default.moveItem(at: physical, to: moved)
        check("missing settings cannot mean no phone key", try unproven(publicKey, in: roster))
        try PrivateStorage.writeAtomically(Data("{".utf8), to: physical, mode: 0o600)
        try child("refresh")
        check("corrupt extra store cannot be repaired by discovery", try unproven(publicKey, in: roster) &&
              (try? Data(contentsOf: physical)) == Data("{".utf8) && (try? Data(contentsOf: evidence)) == current)
        try FileManager.default.removeItem(at: physical)
        try FileManager.default.moveItem(at: moved, to: physical)
        try child("refresh")
        let restored = try Data(contentsOf: evidence)
        try PrivateStorage.writeAtomically(saved, to: evidence, mode: 0o600)
        check("stale settings stamp proves nothing", try unproven(publicKey, in: roster))
        try PrivateStorage.writeAtomically(first, to: evidence, mode: 0o600)
        check("old proof of absence cannot drop a known key", try unproven(publicKey, in: roster))
        try PrivateStorage.writeAtomically(restored, to: evidence, mode: 0o600)
        let lock = try PhonePrivateFile.lock(config.appendingPathComponent("secrets.lock"), exclusive: true)
        let contended = try? source.read()
        lock.release()
        check("a contended physical store never becomes an empty key", contended == nil)
        let data = AssistantProfile.extraDataRoot(extra.id)
        let instance = try PhonePrivateFile.lock(data.appendingPathComponent("instance.lock"), exclusive: true)
        let uncertain = try source.read()
        instance.release()
        check("unknown activity preserves identity and revision", uncertain.entries[1].state == .unknown &&
              uncertain.entries[1].identity == known && uncertain.revision == keyed.revision)
        let row = roster.members[1]
        let reused = MachineDirectory.Member(id: row.id, generation: UUID().uuidString.lowercased(),
                                             name: row.name, character: row.character)
        check("profile reuse cannot consume the old owner's projection",
              try unproven(publicKey, in: .init(revision: roster.revision, members: [roster.members[0], reused])))
        let broken = Data("{".utf8)
        try PrivateStorage.writeAtomically(broken, to: evidence, mode: 0o600)
        try child("refresh")
        check("damaged evidence is never repaired or consumed", try unproven(publicKey, in: roster) &&
              (try? Data(contentsOf: evidence)) == broken)
        try PrivateStorage.writeAtomically(restored, to: evidence, mode: 0o600)
        try ReplacementEpoch.advance(at: data.appendingPathComponent(ReplacementEpoch.fileName))
        check("replacement epoch invalidates cached facts", try unproven(publicKey, in: roster))
        try child("refresh")
        let beforeRename = try source.read()
        let rename = try AssistantOperation(operationID: "rename", computer: view.computer, target: known,
                                            revision: beforeRename.revision, action: .edit(name: "Studio", character: nil))
        let renamed = try await lifecycle.apply(rename, access: access)
        let afterRename = try source.read()
        check("a look sees a new name", seen()?.name == "Studio")
        check("offline rename publishes only with the matching owner mirror",
              renamed.code == .applied && afterRename.entries[1].name == "Studio" && afterRename.entries[1].identity == known)
        guard PhoneLinkEpoch.writeFresh(directory: data) == .written else { throw EnrollmentWait.runtime }
        check("reset epoch invalidates evidence", try unproven(publicKey, in: MachineDirectory().status()))
        try child("relink")
        let relinked = try source.read()
        let target = relinked.entries[1].identity
        check("a new validated link advances revision", target.key != nil && target.key != known.key &&
              relinked.revision > afterRename.revision)
        let deletion = try AssistantOperation(operationID: "remove", computer: view.computer, target: target,
                                             revision: relinked.revision, action: .delete(confirmedName: "Studio"))
        var interrupted = lifecycle
        interrupted.stop = { _, validate in
            try validate()
            throw AssistantLifecycle.Refusal(.stopFailed)
        }
        let refusal = try AssistantOperation(operationID: "failed-stop", computer: view.computer, target: target,
                                             revision: relinked.revision, action: deletion.action)
        let refused = try await interrupted.apply(refusal, access: access)
        let intact = try source.read()
        check("stop failure never becomes deletion", refused.code == .stopFailed && intact.entries == relinked.entries &&
              intact.revision == relinked.revision)
        let stopping = S4Flag()
        lifecycle.stop = { actual, validate in
            try validate()
            let doc = try AssistantRegistry.read(paths)
            stopping.set(actual == target && doc?.record(target.id)?.state == "removing")
        }
        let removed = try await lifecycle.apply(deletion, access: access)
        let final = try source.read()
        check("removing revalidates the known key and only committed deletion omits it",
              stopping.value && removed.code == .applied && final.entries.count == 1 && final.revision > relinked.revision)
        let edit = try AssistantOperation(operationID: "main-name", computer: view.computer,
                                         target: final.entries[0].identity, revision: final.revision,
                                         action: .edit(name: "Main", character: nil))
        let edited = try await lifecycle.apply(edit, access: access)
        let mirrored = try source.read()
        check("main mirror refresh keeps the same computer", edited.code == .applied &&
              mirrored.entries[0].name == "Main" && mirrored.computer == view.computer)
        try await AssistantControl.create(.init(profile: extra.id, displayName: "Studio",
                                                 homeFolder: homes.appendingPathComponent("reused")))
        let replacement = try source.read()
        guard replacement.entries.count == 2 else { throw EnrollmentWait.membership }
        let newRow = replacement.entries[1].identity
        check("reused profile with the same spelling has a new unkeyed generation",
              newRow.id == extra.id && newRow.generation != extra.generation && newRow.key == nil)
        manager.isPolling = false
        manager.sealUpgradeWork(exiting: false)
        MemberEntry.current?.release()
        lease.release()
        check("a retained request cannot outlive main", (try? source.read()) == nil)
        try child("key")
        let restarted = runChild(Array(arguments.dropFirst(2)), stdin: "restart\n" + newRow.generation + "\n")
        check("owner can establish evidence with main absent and a fresh main discovers it offline",
              restarted.status == 0)
    }

    private func observationExtra() async throws {
        let id = AssistantProfile.selectedName
        guard let row = registry()?.record(id), row.state == "active", let action = readLine() else { throw EnrollmentWait.owner }
        let member = try MemberLease.create(in: MemberLeases.extraDirectory(id, generation: row.generation),
                                            role: "assistant", sessionKind: "daemon", profile: id)
        MemberEntry.setTestMember(member)
        defer { member.release(); MemberEntry.setTestMember(nil) }
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { lease.release() }
        switch action {
        case "refresh": DirectoryIdentity.refresh()
        case "key":
            let identity = PhonePublicIdentity.stored(in: StoragePaths.configRoot)
            try KeychainHelper.installFirstPhoneKey(String(repeating: "2", count: 64), stamp: identity.stamp()) {
                member.verifiesCurrentProcess() && lease.verifiesOwner()
            }
        case "relink":
            try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: String(repeating: "3", count: 64))
        case "save": try KeychainHelper.save(key: ProviderProfiles.openaiModelKey, value: "extra-fixture-model")
        case "live":
            try SelftestOwnerImage.verifySidecar(member)
            let manager = ConversationManager()
            // This fixture has no usable provider. As on main, simulate a
            // full session so a turn owns the slot outside setup mode.
            manager.runMode = .full
            manager.isPolling = true
            defer { manager.isPolling = false }
            for working in [false, true] {
                manager.activeRunId = working ? UUID() : nil
                try FileHandle.standardOutput.write(contentsOf: Data([1]))
                guard readLine() == "next" else { throw EnrollmentWait.runtime }
            }
            manager.activeRunId = nil
        #if os(macOS)
        case "background":
            let manager = ConversationManager()
            manager.runMode = .full
            manager.isPolling = true
            defer { manager.isPolling = false; manager.upgradeMonitorTask?.cancel() }
            let ahead = Ahead()
            UpgradeWork.shared.useClockForTesting { ahead.now }
            manager.startUpgradeMonitor(poll: 0.1)
            var command: BackgroundProcessRegistry.Handle?
            // Read beside the main actor, where the monitor runs.
            while let line = await withCheckedContinuation({ reply in DispatchQueue.global().async { reply.resume(returning: readLine()) } }) {
                switch line {
                case "later": ahead.jump()
                case "start":
                    manager.activeRunId = UUID()
                    command = try await BackgroundProcessRegistry.shared.start(command: "sleep 120", workdir: nil, description: "fixture")
                    manager.activeRunId = nil
                case "stuck":
                    // No turn this time, and what it said before can't be taken back for the next few looks.
                    DirectoryActivity.failWithdrawalForTesting = true
                    command = try await BackgroundProcessRegistry.shared.start(command: "sleep 120", workdir: nil, description: "fixture")
                    try await Task.sleep(nanoseconds: 500_000_000)
                    DirectoryActivity.failWithdrawalForTesting = false
                case "stop":
                    guard let id = command?.id, await BackgroundProcessRegistry.shared.kill(handleId: id) else { throw EnrollmentWait.runtime }
                default: throw EnrollmentWait.runtime
                }
                try FileHandle.standardOutput.write(contentsOf: Data([1]))
            }
        #endif
        default: throw EnrollmentWait.runtime
        }
    }

    #if os(macOS)
    /// This computer's clock, moved on by more than two minutes at a time. Both processes move theirs together.
    private final class Ahead: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 0
        var now: TimeInterval { lock.withLock { ProcessInfo.processInfo.systemUptime + seconds } }
        func jump() { lock.withLock { seconds += 121 } }
    }

    /// A command that outlives its turn in another assistant. Two minutes after that turn its tile rests, and the turn is all
    /// the first assistant could see of it. Before an automatic update it has to know about the command.
    private func backgroundWork(_ arguments: [String], manager: ConversationManager, source: DirectoryObservations,
                                signal: URL, launch: HostContext.State) async throws {
        let ahead = Ahead()
        let hosted = HostContext.read(environment: [HostContext.hostKey: "mac-app/1", HostContext.featuresKey: "unified_updates",
                                                    HostContext.nonceKey: "fixture"], pid: getpid(), headless: true)
        HostContext.setForTesting(hosted)
        let recovered = manager.startupRecoveryDone, writer = SettingsClient.inProcessWriter
        manager.startupRecoveryDone = true
        SettingsClient.inProcessWriter = manager.settingsWriter
        UpgradeWork.shared.useClockForTesting { ahead.now }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = UpgradeService.executableURL
        child.arguments = arguments
        child.environment = ProcessInfo.processInfo.environment.merging([AssistantProfile.experimentalKey: "1"]) { $1 }
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        let send = input.fileHandleForWriting
        defer {
            try? send.close()
            child.waitUntilExit()
            HostContext.setForTesting(launch)
            manager.startupRecoveryDone = recovered
            SettingsClient.inProcessWriter = writer
            UpgradeWork.shared.useClockForTesting { ProcessInfo.processInfo.systemUptime }
        }
        func say(_ line: String) throws {
            try send.write(contentsOf: Data((line + "\n").utf8))
            while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty { if byte.first == 1 { return } }
            throw EnrollmentWait.runtime
        }
        func free() async -> Bool { await manager.everyoneIsFree(for: "upgrade_request", ["automatic": true]) != nil }
        /// Two minutes in which nobody begins or ends anything. An end that is noticed late begins them again.
        func quiet(_ settled: () async -> Bool) async throws -> Bool {
            for _ in 0..<5 {
                ahead.jump()
                try say("later")
                if await transportEventually(3, settled) { return true }
            }
            return false
        }
        try send.write(contentsOf: Data("background\n".utf8))
        check("an assistant at rest says that nothing of it runs", try await quiet(free))
        try say("start")
        let rests = try await quiet { UpgradeWork.shared.free != nil }
        var allowed = 0
        for _ in 0..<20 {   // the extra looks every tenth of a second
            if await free() { allowed += 1 }
            try await Task.sleep(nanoseconds: 75_000_000)
        }
        let still = await transportEventually(3) { UpgradeWork.shared.free != nil }
        // The list also says whether one can be created, and that depends on the app. Read as it was before, it stays the same list.
        HostContext.setForTesting(launch)
        let tile = try source.read().entries[1].state
        HostContext.setForTesting(hosted)
        check("a command that outlives its turn isn't on the tile, and no automatic update begins beside it",
              rests && still && allowed == 0 && tile == .free, "\(rests) \(still) \(allowed) \(tile)")
        try say("stop")
        check("…and once it has ended one may begin", try await quiet(free))
        func saysFree() throws -> Bool { try PhonePrivateFile.read(signal, limit: 53)?.count == 53 }
        let before = try saysFree()
        try say("stuck")
        let takenBack = await transportEventually(3) { (try? saysFree()) == false }
        check("what an assistant said of itself and can't take back at first is taken back soon after", before && takenBack, "\(before) \(takenBack)")
        try say("stop")
    }
    #endif

    /// A new assistant that nothing has started yet has no `instance.lock`.
    private func neverStarted(_ extra: DirectoryIdentity, source: DirectoryObservations) throws {
        let paths = AssistantRegistry.Paths.live
        let instance = extra.data.appendingPathComponent("instance.lock")
        func state() -> ComputerDirectory.State {
            DirectoryActivity.extra(extra, executable: UpgradeService.executableURL.path)
        }
        guard !FileManager.default.fileExists(atPath: instance.path), registry()?.record(extra.profile)?.autostart == true
        else { throw EnrollmentWait.membership }
        let coming = state()
        try ExtrasRunner.NotStarted.write([extra.generation], paths)
        check("an assistant whose first start failed early didn't start", state() == .failed)
        try ExtrasRunner.NotStarted.write([], paths)

        try AssistantControl.setAutostart(extra.profile, false, registryPaths: paths)
        let listed = try source.read()
        check("an assistant that never ran and is switched off is off, for the phones too",
              state() == .off && listed.entries[1].state == .off)
        let leases = MemberLeases.extraDirectory(extra.profile, generation: extra.generation)
        let lease = try MemberLease.create(in: leases, role: "assistant", sessionKind: "chat", profile: extra.profile)
        let starting = state()
        lease.release()
        check("one that is about to start, or is just starting for the first time, can't be told yet",
              coming == .unknown && starting == .unknown && state() == .off)

        let odd = leases.appendingPathComponent("odd.lock")
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: false)
        let unread = state()
        try FileManager.default.removeItem(at: odd)
        let aside = extra.data.deletingLastPathComponent().appendingPathComponent("aside")
        try FileManager.default.moveItem(at: extra.data, to: aside)
        let missing = state()
        try FileManager.default.moveItem(at: aside, to: extra.data)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extra.data.path)
        let open = state()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: extra.data.path)
        try UpgradeBarrier.writeBarrier(.init(id: "never", state: .open, targetVersion: "9", targetSequence: 9, openedAt: Date(),
                                              coordinator: .init(lease: "", pid: 0, processStartTime: ""), participants: nil,
                                              committedBinarySHA256: nil, reason: nil))
        let updating = state()
        try FileManager.default.removeItem(at: UpgradeBarrier.Paths.live.barrier)
        check("folders that can't be read or aren't private, and an update, prove nothing",
              [unread, missing, open, updating].allSatisfy { $0 == .unknown } && state() == .off)
        try AssistantControl.setAutostart(extra.profile, true, registryPaths: paths)
    }

    private func liveObservation(_ arguments: [String], source: DirectoryObservations, expected: ComputerDirectory,
                                 watch: inout PhoneListWatch) throws {
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = UpgradeService.executableURL
        child.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env[AssistantProfile.experimentalKey] = "1"
        child.environment = env
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        let send = input.fileHandleForWriting
        defer { try? send.close(); child.waitUntilExit() }
        try send.write(contentsOf: Data("live\n".utf8))
        for state in [ComputerDirectory.State.free, .working] {
            var ready = false
            for _ in 0..<4096 {
                guard let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty else { break }
                if byte.first == 1 { ready = true; break }
            }
            guard ready else { throw EnrollmentWait.runtime }
            let view = try source.read()
            check("live extra \(state.rawValue) has the same revision", view.entries[1].state == state &&
                  view.entries[1].identity == expected.entries[1].identity && view.revision == expected.revision)
            let row = watch.look(main: expected.computer)?.last
            check("a look sees the started assistant, and its \(state.rawValue) turn slot is no reason to read again",
                  row?.state == .on && row?.key == expected.entries[1].identity.key && watch.reads == 2)
            let entry = expected.entries[1]
            if view.entries[1].state != state {
                let phase = activityFailurePhase(entry.identity, pid: child.processIdentifier, expected: state)
                print("Live observation failed at \(phase)")
            }
            if view.entries[1].identity != entry.identity { print("Live observation failed at identity comparison") }
            if view.revision != expected.revision { print("Live observation failed at revision comparison") }
            if state == .free {
                let extra = DirectoryIdentity(profile: entry.identity.id, generation: entry.identity.generation,
                                              main: expected.entries[0].identity.generation, name: entry.name)
                check("a live extra cannot attest a different executable",
                      DirectoryActivity.extra(extra, executable: "") == .unknown)
                // It hasn't said so, for example because it started a moment ago.
                check("free on the tile isn't an answer to whether anything else of it runs",
                      DirectoryActivity.extra(extra, executable: UpgradeService.executableURL.path, quietAt: 1) == .working)
            }
            try send.write(contentsOf: Data("next\n".utf8))
        }
    }

    // The child is still waiting for the next command. Probe only after a
    // mismatch and report only a fixed phase, never the evidence or errors.
    private func activityFailurePhase(_ extra: AssistantIdentity, pid: Int32,
                                      expected: ComputerDirectory.State) -> StaticString {
        let root = AssistantProfile.extraDataRoot(extra.id)
        let instance = root.appendingPathComponent("instance.lock")
        let signal = root.appendingPathComponent("directory-activity")
        guard let stamp = try? PhoneEnrollmentOwners.held(instance) else { return "instance lock" }
        guard (try? PhonePrivateFile.read(instance, limit: 128)) == Data("\(pid) daemon\n".utf8)
        else { return "instance record" }
        guard let live = try? PhoneEnrollmentOwners.held(signal) else { return "activity lock" }
        guard let bytes = try? PhonePrivateFile.read(signal, limit: 37), bytes.count == 37,
              let uuid = String(data: bytes.prefix(36), encoding: .utf8), MachineDirectory.validGeneration(uuid)
        else { return "activity record" }
        guard bytes.last == (expected == .working ? 87 : 70) else { return "turn publication" }
        let folder = MemberLeases.extraDirectory(extra.id, generation: extra.generation)
        guard (try? PhonePrivateFile.directory(folder)) != nil else { return "member directory" }
        let lease = folder.appendingPathComponent(uuid + ".lock")
        guard let held = try? PhoneEnrollmentOwners.held(lease) else { return "member lock" }
        guard let data = try? PhonePrivateFile.read(folder.appendingPathComponent(uuid + ".json"), limit: 65536)
        else { return "sidecar read" }
        guard let json = try? LinkJSON.parse(bytes: Array(data), maximumBytes: 65536), json.members?.count == 10,
              let side = try? JSONDecoder().decode(MemberLease.Sidecar.self, from: data)
        else { return "sidecar format" }
        guard side.pid == pid, pid > 1, pid != getpid(), side.profile == extra.id, side.role == "assistant",
              !side.recovery, side.sessionKind == "daemon", MachineDirectory.validGeneration(side.incarnation),
              side.releaseSequence == ReleaseSequence.compiled else { return "sidecar fields" }
        guard side.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8) else { return "sidecar executable" }
        guard ProcessIdentity.startTime(pid) == side.processStartTime else { return "process start" }
        guard let image = ProcessIdentity.executable(pid) else { return "process executable lookup" }
        guard image == side.executable else { return "process executable comparison" }
        guard (try? PhoneEnrollmentOwners.held(instance)) == stamp, (try? PhoneEnrollmentOwners.held(lease)) == held,
              (try? PhonePrivateFile.read(signal, limit: 37)) == bytes, (try? PhoneEnrollmentOwners.held(signal)) == live
        else { return "lock and activity recheck" }
        return "directory projection or transient probe"
    }
}
