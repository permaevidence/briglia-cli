import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// One observation per process, armed only for the two ordinary first
/// attempts. Never read a second frame or retry a failed identity check.
final class RenameFailureProbe: @unchecked Sendable {
    static let shared = RenameFailureProbe()
    private let lock = NSLock()
    private var armed = false
    private var failure: String?

    fileprivate func arm() {
        lock.withLock {
            failure = nil
            armed = true
        }
    }

    func record(_ phase: LiveRename.Phase, _ socket: PhoneEnrollmentSocket, extra: Bool = false) {
        lock.withLock {
            guard armed, failure == nil else { return }
            let expired = PhoneEnrollmentSocket.now >= socket.deadline
            var eof: Bool?
            if phase == .finalPeer || phase == .receiveMirror {
                // Sample EOF while the failing descriptor is still ours.
                var byte: UInt8 = 0
                eof = recv(socket.fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT)) == 0
            }
            // The extra runs on a dispatch queue. Its admission ticket and
            // listener token carry withdrawal there, outside the Swift task.
            var detail = "\(phase.rawValue) expired=\(expired)"
            detail += extra ? " current=\(socket.current())" : " cancelled=\(Task.isCancelled)"
            if let eof { detail += " eof=\(eof)" }
            failure = detail
        }
    }

    fileprivate func take() -> String? {
        lock.withLock {
            defer { armed = false; failure = nil }
            return failure
        }
    }
}

/// Separate selected-profile processes, synthetic identities and private
/// roots. The control pipe drives races without timing sleeps or signals.
private final class RenameWorker: @unchecked Sendable {
    enum Step: UInt8 {
        case idle = 1, busy, release, contend, revoke, replace, recover, lostWriter, restore, quit, stranger, pause
        case observe, setup
    }

    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()

    func start() throws {
        child.executableURL = UpgradeService.executableURL
        child.arguments = ["--profile", "work", "__stage4-selftest", "--child", "--only", "live-rename"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        try command(.idle)
    }

    static func byte(_ handle: FileHandle) throws -> UInt8 {
        var item = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 20000) > 0, let data = try handle.read(upToCount: 1),
              let byte = data.first else { throw EnrollmentWait.runtime }
        return byte
    }

    func command(_ step: Step) throws {
        try input.fileHandleForWriting.write(contentsOf: Data([step.rawValue]))
        for _ in 0..<4096 {
            if try Self.byte(output.fileHandleForReading) == 1 { return }
        }
        throw EnrollmentWait.runtime
    }

    func closeInput() { try? input.fileHandleForWriting.close() }

    func step(_ step: Step) async throws {
        try await PhoneEnrollmentSocket.io { try self.command(step) }
    }

    func finished() -> Bool { !child.isRunning && child.terminationStatus == 0 }
}

extension Stage4Harness {
    func liveRenameSection() async throws {
        let home = UpgradeService.installDir
        let paths = AssistantRegistry.Paths.live
        let profile = "work"
        let config = AssistantProfile.extraConfigRoot(profile)
        let data = AssistantProfile.extraDataRoot(profile)
        guard home.lastPathComponent.hasPrefix(Stage4Selftest.rootPrefix),
              [StoragePaths.configRoot, StoragePaths.dataRoot, paths.root, paths.machine,
               MachinePaths.defaultConfigRoot(), MachinePaths.defaultDataRoot(), config, data].allSatisfy({
                  $0.resolvingSymlinksInPath().path.hasPrefix(home.path + "/home/")
              }), SoloPublication.enter() else { throw EnrollmentWait.owner }
        let bootstrap = AssistantProfile.isDefault
        if bootstrap {
            guard !AssistantRegistry.exists() else { throw EnrollmentWait.membership }
            for url in [config, data, StoragePaths.configRoot, StoragePaths.dataRoot] {
                try PrivateStorage.ensureDirectory(url, mode: 0o700)
            }
            _ = try UpgradeIntentStore.live.startup(now: 1)
            let meta = AssistantProfile.Metadata(version: 1, name: profile, displayName: "Work",
                createdAt: Date(timeIntervalSince1970: 1), homeFolder: home.appendingPathComponent("landing").path)
            try PrivateStorage.writeAtomically(try AssistantProfile.encodeMetadata(meta),
                                              to: AssistantProfile.metadataURL(profile), mode: 0o600)
            try AssistantRegistry.withLock(paths) { doc in
                var initial = AssistantRegistry.Document(version: 1, records: [
                    AssistantRegistry.newRecord(name: "default", displayName: "First"),
                    AssistantRegistry.newRecord(name: profile, displayName: "Work")
                ])
                try MachineDirectory.assign(&initial)
                doc = initial
            }
        }
        guard let row = registry()?.record(profile), AssistantProfile.isDefault || AssistantProfile.selectedName == profile
        else { throw EnrollmentWait.owner }
        let folder = bootstrap ? MemberLeases.defaultDirectory() : MemberLeases.extraDirectory(profile, generation: row.generation)
        let member = try MemberLease.create(in: folder, role: "assistant", sessionKind: "daemon",
                                            profile: AssistantProfile.selectedName)
        MemberEntry.setTestMember(member)
        defer { MemberEntry.current?.release(); MemberEntry.setTestMember(nil) }
        try SelftestOwnerImage.verifySidecar(member)
        let lease = try InstanceLease.acquire(label: "daemon").get()
        defer { lease.release() }
        let fixture = [KeychainHelper.assistantNameKey: bootstrap ? "First" : "Work",
                       KeychainHelper.phoneLinkKeyKey: String(repeating: bootstrap ? "1" : "2", count: 64),
                       "untouched": "sentinel"]
        let lock = try PhonePrivateFile.lock(StoragePaths.configRoot.appendingPathComponent("secrets.lock"),
                                             exclusive: true, create: true)
        try PhonePrivateFile.write(JSONEncoder().encode(fixture), HostStoredState.settingsFile)
        lock.release()
        let manager = ConversationManager()
        manager.startupRecoveryDone = true
        manager.runMode = .full
        manager.isPolling = true
        SettingsSupersede.install()
        SettingsClient.inProcessWriter = manager.settingsWriter
        defer {
            SettingsClient.inProcessWriter = nil
            SettingsSupersede.uninstall()
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
        }
        if !bootstrap { return try await renameOwner(manager, folder) }
        manager.activateUpgradeWorker(lease, kind: "daemon")
        let owner = try DirectoryObservations.Owner(manager)
        let worker = RenameWorker()
        defer { worker.closeInput() }
        try await PhoneEnrollmentSocket.io { try worker.start() }
        let source = try owner.prepare()
        let view = try source.read()
        let target = view.entries[1].identity
        let expected = try LinkSecretKey(hex: String(repeating: "2", count: 64)).publicKey
        check("both authenticated owners are distinct and the live extra is keyed",
              target.key == expected && target.generation == row.generation && view.entries[1].state == .free)
        let valid = S4Flag(), stopped = S4Flag()
        valid.set(true)
        let access = AssistantLifecycle.Access(computer: view.computer, caller: .local(installation: "test", caller: "local")) {
            _, key in valid.value && key == view.computer
        }
        func request(_ id: String, _ name: String, _ character: AssistantCharacter? = nil,
                     identity: AssistantIdentity? = nil) throws -> AssistantOperation {
            try AssistantOperation(operationID: id, computer: view.computer, target: identity ?? target,
                                   revision: source.read().revision, action: .edit(name: name, character: character))
        }
        var service = source.lifecycle()
        service.stop = { _, _ in stopped.set(true); throw EnrollmentWait.runtime }
        service.reconcile = { stopped.set(true) }
        let old = try await service.apply(request("missing", "Denied"), access: access)
        check("uninstalled owner routing remains busy", old.code == .busy && registry()?.record(profile) == row)
        var silent = service
        silent.liveRename = { _, _ in }
        let noOp = try request("silent", "Denied")
        let unknown = try await silent.apply(noOp, access: access)
        let consumed = try await silent.apply(noOp, access: access)
        check("no witness means no success or repeat", !unknown.code.ok && consumed.code == .failed &&
              registry()?.record(profile) == row)
        service.liveRename = try await owner.liveRename()
        try await worker.step(.stranger)
        check("a same-UID client outside the primary gets neither a greeting nor a reservation",
              registry()?.record(profile) == row)
        let changed = try AssistantIdentity(id: profile, generation: UUID().uuidString.lowercased(), key: expected)
        let stale = try await service.apply(request("stale", "Denied", identity: changed), access: access)
        let wrong = try AssistantIdentity(id: profile, generation: target.generation, key: nil)
        let mismatch = try await service.apply(request("key", "Denied", identity: wrong), access: access)
        check("wrong generation or missing public key is stale", stale.code == .stale && mismatch.code == .stale)
        try await worker.step(.busy)
        let conflict = try await service.apply(request("busy", "Denied"), access: access)
        try await worker.step(.release)
        check("writer conflict never queues or renames offline", !conflict.code.ok && registry()?.record(profile) == row)
        let route = service.liveRename!
        var racing = service
        racing.liveRename = { request, publish in
            try await worker.step(.replace)
            try await route(request, publish)
        }
        let replaced = try await racing.apply(request("replacement", "Denied"), access: access)
        check("new worker of the same generation cannot inherit admission",
              !replaced.code.ok && registry()?.record(profile) == row)
        racing.liveRename = { request, publish in
            try await worker.step(.contend)
            try await route(request, publish)
        }
        let concurrent = try await racing.apply(request("other", "Denied"), access: access)
        check("owner's concurrent rename wins and invalidates the old projection",
              !concurrent.code.ok && registry()?.record(profile)?.displayName == "Local")
        for step in [RenameWorker.Step.revoke, .lostWriter, .pause] {
            var broken = service
            let hit = S4Flag()
            broken.checkpoint = { phase in
                if phase == .beforePublication { try worker.command(step); hit.set(true) }
            }
            let op = try request("cancel-\(step.rawValue)", "Denied")
            let result = try await broken.apply(op, access: access)
            try await worker.step(.restore)
            let again = try await service.apply(op, access: access)
            check("writer withdrawal or EOF fences the staged publication (\(step.rawValue))",
                  hit.value && !result.code.ok && !again.code.ok && registry()?.record(profile)?.displayName == "Local")
        }
        var revoked = service
        revoked.checkpoint = { if $0 == .beforePublication { valid.set(false) } }
        let withdrawal = try request("caller", "Denied")
        let refused = try await revoked.apply(withdrawal, access: access)
        valid.set(true)
        try await worker.step(.idle)
        let refusedAgain = try await service.apply(withdrawal, access: access)
        check("original caller authority is rechecked after staging", refused.code == .revoked && refusedAgain.code == .revoked)
        var timeout = service
        let expired = S4Flag()
        timeout.liveRename = { request, publish in
            try await route(request) {
                request.permit.expireForTesting()
                expired.set(true)
                try publish()
            }
        }
        let early = try request("early", "Denied")
        let timedOut = try await timeout.apply(early, access: access)
        try await worker.step(.idle)
        let earlyRetry = try await service.apply(early, access: access)
        check("expired reservation at commit consumes the attempt without a write",
              expired.value && !timedOut.code.ok && !earlyRetry.code.ok && registry()?.record(profile)?.displayName == "Local")
        let before = try Data(contentsOf: HostStoredState.settingsFile)
        let rename = try request("exact", "Café", .hugo)
        try await worker.step(.observe)
        RenameFailureProbe.shared.arm()
        let applied = try await service.apply(rename, access: access)
        reportRenamePhase(applied)
        try await worker.step(.idle)
        let repeated = try await service.apply(rename, access: access)
        let mirrored = try source.read()
        check("one publication, one extra mirror and one revision on replay",
              applied.code == .applied && repeated == applied && mirrored.revision == view.revision + 2 &&
              mirrored.entries[1].identity == target && mirrored.entries[1].character == .hugo &&
              mirrored.entries[1].name.utf8.elementsEqual("Café".utf8) &&
              (try? Data(contentsOf: HostStoredState.settingsFile)) == before,
              renameFailure(rename, applied, replay: (repeated, mirrored, view.revision + 2)))
        let differentBytes = try request("bytes", "Cafe\u{301}")
        try await worker.step(.observe)
        RenameFailureProbe.shared.arm()
        let exact = try await service.apply(differentBytes, access: access)
        reportRenamePhase(exact)
        try await worker.step(.idle)
        check("canonical equivalents retain the exact new bytes", exact.code == .applied &&
              registry()?.record(profile)?.displayName.utf8.elementsEqual("Cafe\u{301}".utf8) == true,
              renameFailure(differentBytes, exact))
        var patient = service
        let tried = S4Flag(), freed = S4Flag()
        patient.liveRename = { request, publish in
            if tried.value, !freed.value {
                try await worker.step(.release)
                freed.set(true)
            }
            tried.set(true)
            try await route(request, publish)
        }
        try await worker.step(.busy)
        let waited = try await patient.apply(request("waited", "Patient"), access: access)
        if !freed.value { try await worker.step(.release) }
        try await worker.step(.idle)
        check("an extra that is busy for a moment takes its new name afterwards",
              freed.value && waited.code == .applied && registry()?.record(profile)?.displayName == "Patient",
              "\(waited.code.rawValue), step \(patient.trail.step)")
        try await worker.step(.setup)
        let unset = try await service.apply(request("unset", "Nova"), access: access)
        try await worker.step(.idle)
        check("an extra whose AI has not been chosen yet takes its new name while it runs",
              unset.code == .applied && registry()?.record(profile)?.displayName == "Nova",
              "\(unset.code.rawValue), step \(service.trail.step)")
        // The installer puts a program in place without a record, so that of
        // an older update stays. One of another program is still refused.
        let installed = UpgradeBarrier.Paths.live.installed
        try UpgradeBarrier.writeFile(UpdateFixture.record(ReleaseSequence.compiled, executable: "/another/briglia"), to: installed)
        let foreign = try await service.apply(request("foreign", "Denied"), access: access)
        try await worker.step(.idle)
        check("no new name while the record names another program with the same number",
              !foreign.code.ok && registry()?.record(profile)?.displayName == "Nova")
        try UpgradeBarrier.writeFile(UpdateFixture.record(ReleaseSequence.compiled - 1, executable: "/another/briglia"), to: installed)
        let byHand = try await service.apply(request("by-hand", "Nora"), access: access)
        try await worker.step(.idle)
        try FileManager.default.removeItem(at: installed)
        check("a running extra takes its new name although an older update's record is still there",
              byHand.code == .applied && registry()?.record(profile)?.displayName == "Nora",
              "\(byHand.code.rawValue), step \(service.trail.step)")
        timeout.liveRename = { request, publish in
            try await route(request) {
                try publish()
                request.permit.expireForTesting()
            }
        }
        let late = try request("late", "After")
        let lateLoss = try await timeout.apply(late, access: access)
        try await worker.step(.recover)
        let lateRetry = try await service.apply(late, access: access)
        check("post-commit timeout recovers only the original decision",
              lateLoss.code == .unavailable && lateRetry.code == .applied &&
              lateRetry.revision == late.revision.map { $0 + 1 } && registry()?.record(profile)?.displayName == "After")
        let lost = try request("lost", "Recovered")
        let cut = S4Flag()
        PrivateStorage.failPostRenameBarrierForTesting = { path in
            if path == paths.registry.path, (try? worker.command(.revoke)) != nil { cut.set(true) }
            return false
        }
        defer { PrivateStorage.failPostRenameBarrierForTesting = nil }
        let interrupted = try await service.apply(lost, access: access)
        PrivateStorage.failPostRenameBarrierForTesting = nil
        let witness = registry()?.lifecycle
        check("loss after registry commit leaves a witnessed uncertain result",
              cut.value && interrupted.code == .unavailable && witness?.phase == .applied &&
              registry()?.record(profile)?.displayName == "Recovered")
        try await worker.step(.recover)
        try await worker.step(.quit)
        worker.closeInput()
        guard await HostContractLab.waitUntilAsync(10, { worker.finished() }) else { throw EnrollmentWait.runtime }
        // Even a recovery-only offline helper would fail to take this lease.
        let excluded = try PhonePrivateFile.lock(data.appendingPathComponent("instance.lock"), exclusive: true)
        defer { excluded.release() }
        try await service.recover(access: access)
        let replay = try await service.apply(lost, access: access)
        check("stopped worker recovers once with no signal, new edit or runner",
              replay.code == .applied && replay.revision == lost.revision.map { $0 + 1 } &&
              registry()?.lifecycle == witness && !stopped.value)
        try renameFrames()
        try await RenameCloseChecks.run()
    }

    private func reportRenamePhase(_ result: AssistantOperationResult) {
        let failure = RenameFailureProbe.shared.take()
        if result.code != .applied { print("clientPhase=\(failure ?? "outsideFinalExchange")") }
    }

    // check evaluates its detail only on failure. Observe the last witness
    // without opening a writable journal, recovering or projecting again.
    private func renameFailure(
        _ op: AssistantOperation, _ result: AssistantOperationResult,
        replay: (reply: AssistantOperationResult, view: ComputerDirectory, expected: Int64)? = nil
    ) -> String {
        var detail = "result=\(result.code.rawValue)"
        guard case .edit(let name?, let character) = op.action, let base = op.revision else { return detail }
        if let replay {
            let entry = replay.view.entries.dropFirst().first
            let same = replay.reply == result
            let revision = replay.view.revision == replay.expected
            let target = entry?.identity == op.target
            let avatar = entry?.character == character
            let spelling = entry?.name.utf8.elementsEqual(name.utf8) == true
            detail += " replay=\(replay.reply.code.rawValue) sameReply=\(same) expectedRevision=\(revision)"
            detail += " sameTarget=\(target) character=\(avatar) projectedSpelling=\(spelling)"
            // The final comparison ran only if every preceding condition passed.
            if result.code == .applied && same && revision && target && avatar && spelling {
                detail += " mainComparison=failed"
            }
        }
        guard let doc = registry(), let row = doc.record(op.target.id) else { return detail + " row=unknown" }
        detail += " storedSpelling=\(row.displayName.utf8.elementsEqual(name.utf8))"
        detail += " advancedOnce=\(doc.directory?.number == base + 1)"
        guard let witness = doc.lifecycle else { return detail + " witness=absent" }
        let folder = AssistantRegistry.Paths.live.machine.appendingPathComponent("assistant-operations")
        guard let dir = try? UpgradeFiles.folder(folder, create: false),
              let receipt = try? AssistantLifecycle.Journal.read(witness.slot, in: dir) else {
            return detail + " receipt=unknown"
        }
        guard receipt.body == RuntimeFS.sha256(Data(op.json.encoded().utf8)),
              receipt.spelling == RuntimeFS.sha256(Data(name.utf8)),
              witness == receipt.witness(.applied) else { return detail + " witness=mismatch" }
        let code = receipt.code.map { AssistantOperationResult.Code(rawValue: $0)?.rawValue ?? "unknown" }
        return detail + " witness=matched live=\(receipt.liveWorker != nil) receipt=\(code ?? "unfinished")"
    }

    private func renameOwner(_ manager: ConversationManager, _ folder: URL) async throws {
        DirectoryIdentity.refresh()
        let writer = manager.settingsWriter
        // As a running extra does it at its start, not opened by hand.
        func open() async throws {
            AppChatSocketServer.shared.start(manager: manager)
            guard let generation = MemberEntry.generation else { throw EnrollmentWait.membership }
            let url = LiveRename.endpoint(try PhoneEnrollmentOwners.live(profile: "work", generation: generation, main: false))
            guard await HostContractLab.waitUntilAsync(5, { (try? LiveRename.socketIdentity(url)) != nil })
            else { throw EnrollmentWait.runtime }
        }
        try await open()
        var blocker: SettingsCommitGate.Token?
        defer {
            AppChatSocketServer.shared.stop()
            if let blocker { writer.gate.release(blocker) }
        }
        while true {
            let byte = try await PhoneEnrollmentSocket.io { try RenameWorker.byte(.standardInput) }
            guard let step = RenameWorker.Step(rawValue: byte) else { throw EnrollmentWait.runtime }
            switch step {
            case .observe:
                RenameFailureProbe.shared.arm()
            case .setup:
                // An assistant without an AI starts like this.
                AppChatSocketServer.shared.stop()
                manager.runMode = .setup
                try await open()
            case .stranger:
                // This process owns the extra and has the correct UID. It
                // must still be rejected before the first request byte.
                try await PhoneEnrollmentSocket.io {
                    guard let generation = MemberEntry.generation else { throw EnrollmentWait.membership }
                    let owners = try PhoneEnrollmentOwners.live(profile: "work", generation: generation, main: false)
                    let path = LiveRename.endpoint(owners).path
                    let socket = try PhoneEnrollmentSocket.connectOwner(path, deadline: PhoneEnrollmentSocket.now + 1,
                                                                         current: { true })
                    defer { close(socket.fd) }
                    var item = pollfd(fd: socket.fd, events: Int16(POLLIN), revents: 0)
                    var byte: UInt8 = 0
                    guard poll(&item, 1, 1500) > 0, recv(socket.fd, &byte, 1, Int32(MSG_DONTWAIT)) == 0
                    else { throw EnrollmentWait.owner }
                }
            case .busy:
                blocker = writer.gate.acquireIfIdle()
                guard blocker != nil else { throw EnrollmentWait.runtime }
            case .release:
                guard let token = blocker else { throw EnrollmentWait.runtime }
                writer.gate.release(token)
                blocker = nil
            case .contend:
                guard let token = writer.gate.acquireIfIdle() else { throw EnrollmentWait.runtime }
                defer { writer.gate.release(token) }
                try AssistantName.set("Local", mode: .assistant)
            case .replace:
                AppChatSocketServer.shared.stop()
                MemberEntry.current?.release()
                MemberEntry.setTestMember(try MemberLease.create(in: folder, role: "assistant",
                                                                sessionKind: "daemon", profile: "work"))
                try await open()
            case .revoke, .lostWriter, .pause:
                guard writer.gate.isHeld, writer.gate.acquireIfIdle() == nil else { throw EnrollmentWait.runtime }
                if step == .revoke { writer.gate.closeAdmission(reason: "test") }
                else if step == .pause { manager.admissionPaused = true }
                else { SettingsClient.inProcessWriter = nil }
            case .idle, .restore, .recover, .quit:
                guard await HostContractLab.waitUntilAsync(5, { !writer.gate.isHeld }) else { throw EnrollmentWait.runtime }
                if let failure = RenameFailureProbe.shared.take() {
                    // stdout belongs to the existing one-byte control pipe.
                    try? FileHandle.standardError.write(contentsOf: Data("extraPhase=\(failure)\n".utf8))
                }
                writer.gate.reopenAdmission()
                manager.admissionPaused = false
                manager.runMode = .full
                SettingsClient.inProcessWriter = writer
                if step == .recover {
                    if case .unavailable = AssistantName.reconcile() { throw EnrollmentWait.runtime }
                }
                let stored = try ProviderAccounts.decode(Data(contentsOf: HostStoredState.settingsFile))
                guard let name = registry()?.record("work")?.displayName,
                      stored[KeychainHelper.assistantNameKey]?.utf8.elementsEqual(name.utf8) == true,
                      AssistantProfile.readMetadata("work")?.displayName.utf8.elementsEqual(name.utf8) == true,
                      stored["untouched"] == "sentinel" else { throw EnrollmentWait.runtime }
            }
            try FileHandle.standardOutput.write(contentsOf: Data([1]))
            if step == .quit { return }
        }
    }

    private func renameFrames() throws {
        let owners = try PhoneEnrollmentOwners.live(profile: "work", generation: UUID().uuidString.lowercased(), main: true)
        check("the rename socket fits wherever the chat socket fits",
              LiveRename.endpoint(owners).path.utf8.count <= owners.extra.socket.path.utf8.count)
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, stream, 0, &fds) == 0 else { throw EnrollmentWait.runtime }
        defer { close(fds[0]); close(fds[1]) }
        let expired = PhoneEnrollmentSocket(fd: fds[0], deadline: 0, current: { true })
        check("timeout before publication refuses the reservation", !expired.waiting() && (try? expired.receive()) == nil)
        let bytes = Array("{\"stage\":\"mirrored\"}".utf8)
        guard bytes.withUnsafeBytes({ write(fds[1], $0.baseAddress!, $0.count) }) == bytes.count else { throw EnrollmentWait.runtime }
        shutdown(fds[1], Int32(SHUT_WR))
        let socket = PhoneEnrollmentSocket(fd: fds[0], deadline: PhoneEnrollmentSocket.now + 1, current: { true })
        check("a timed out or truncated final reply cannot acknowledge the mirror",
              (try? expired.receive()) == nil && (try? socket.receive()) == nil && !socket.waiting())

        // The unused reverse direction has no buffered bytes. Exercise the
        // probe independently of which side wins a real close race.
        let probe = RenameFailureProbe()
        let reverse = PhoneEnrollmentSocket(fd: fds[1], deadline: 0, current: { false })
        probe.record(.finalPeer, reverse)
        guard probe.take() == nil else { throw EnrollmentWait.runtime }
        probe.arm()
        guard probe.take() == nil else { throw EnrollmentWait.runtime }
        probe.arm()
        probe.record(.finalPeer, reverse)
        guard probe.take() == "finalPeer expired=true cancelled=false eof=false",
              shutdown(fds[0], Int32(SHUT_WR)) == 0 else { throw EnrollmentWait.runtime }
        probe.arm()
        probe.record(.finalPeer, reverse)
        probe.record(.receiveMirror, reverse)
        guard probe.take() == "finalPeer expired=true cancelled=false eof=true",
              probe.take() == nil else { throw EnrollmentWait.runtime }
        probe.arm()
        probe.record(.sendMirror, reverse, extra: true)
        guard probe.take() == "sendMirror expired=true current=false" else { throw EnrollmentWait.runtime }
    }
}

/// Exercise the final handoff without a process identity or any disk state.
private enum RenameCloseChecks {
    typealias Socket = PhoneEnrollmentSocket

    static func run() async throws {
        try await lifetime(withdraw: false)
        try await lifetime(withdraw: true)
        try await Socket.io { try refusals() }
        // Cancel only the task performing the synthetic final verification.
        try await Task {
            let (client, server) = try pair()
            defer { close(client); close(server) }
            let socket = Socket(fd: client, deadline: Socket.now + 2, current: { true })
            try denied {
                try LiveRename.verifyWhileConnected(socket) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            guard Task.isCancelled, socket.waiting() else { throw EnrollmentWait.runtime }
        }.value
    }

    private static func pair() throws -> (Int32, Int32) {
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, stream, 0, &fds) == 0 else { throw EnrollmentWait.runtime }
        return (fds[0], fds[1])
    }

    private static func denied(_ body: () throws -> Void) throws {
        do {
            try body()
            throw EnrollmentWait.runtime
        } catch is LiveRename.Denied {}
    }

    private static func lifetime(withdraw: Bool) async throws {
        let (client, server) = try pair()
        let admission = LiveRename.Admission()
        let ticket = admission.ticket()
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let verified = S4Flag()
        async let worker: Void = Socket.io {
            admission.attach(server)
            defer {
                admission.attach(nil)
                close(server)
                entered.continuation.finish()
            }
            // Leave the stream quiet for the first poll. Only the next
            // admission sample lets the client start its final checks.
            let started = S4Flag()
            let socket = Socket(fd: server, deadline: Socket.now + 3, current: {
                if started.value { entered.continuation.yield(()) }
                else { started.set(true) }
                return ticket.current
            })
            if withdraw {
                try denied { try LiveRename.waitForClientClose(socket) }
                guard !ticket.current else { throw EnrollmentWait.runtime }
            } else {
                try LiveRename.waitForClientClose(socket)
                guard verified.value else { throw EnrollmentWait.runtime }
            }
        }
        do {
            defer { close(client) }
            var events = entered.stream.makeAsyncIterator()
            guard await events.next() != nil else { throw EnrollmentWait.runtime }
            let socket = Socket(fd: client, deadline: Socket.now + 2, current: { true })
            if withdraw {
                // Only the remote writer loses admission. The client's own
                // current() stays true even on kernels retaining the peer PID.
                try denied { try LiveRename.verifyWhileConnected(socket) { admission.invalidate() } }
                guard !ticket.current else { throw EnrollmentWait.runtime }
            } else {
                var checks = 0
                try LiveRename.verifyWhileConnected(socket) {
                    guard socket.waiting() else { throw EnrollmentWait.runtime }
                    checks += 1
                }
                guard checks == 1 else { throw EnrollmentWait.runtime }
                verified.set(true)
            }
        }
        try await worker
    }

    private static func refusals() throws {
        let (client, server) = try pair()
        defer { close(client); close(server) }
        let admission = LiveRename.Admission()
        let ticket = admission.ticket()
        let socket = Socket(fd: client, deadline: Socket.now + 2, current: { ticket.current })
        try denied { try LiveRename.verifyWhileConnected(socket) { admission.invalidate() } }
        guard !ticket.current else { throw EnrollmentWait.runtime }

        let live = Socket(fd: client, deadline: socket.deadline, current: { true })
        let expired = Socket(fd: client, deadline: 0, current: { true })
        try denied { try LiveRename.verifyWhileConnected(expired) { throw EnrollmentWait.runtime } }
        do {
            try LiveRename.verifyWhileConnected(live) { throw EnrollmentWait.owner }
            throw EnrollmentWait.runtime
        } catch EnrollmentWait.owner {}
        var extra: UInt8 = 1
        try denied {
            try LiveRename.verifyWhileConnected(live) {
                guard write(server, &extra, 1) == 1 else { throw EnrollmentWait.runtime }
            }
        }
        guard recv(client, &extra, 1, Int32(MSG_DONTWAIT)) == 1 else { throw EnrollmentWait.runtime }
        try denied {
            try LiveRename.verifyWhileConnected(live) {
                guard shutdown(server, Int32(SHUT_RDWR)) == 0 else { throw EnrollmentWait.runtime }
            }
        }
        try denied { try LiveRename.verifyWhileConnected(live) { throw EnrollmentWait.runtime } }

        enum Event: CaseIterable { case expired, stopped, unexpected }
        for event in Event.allCases {
            let (reader, writer) = try pair()
            defer { close(reader); close(writer) }
            let token = AppChatSocketServer.AcceptToken()
            let waiting = Socket(fd: reader, deadline: event == .expired ? 0 : Socket.now + 3,
                                 current: { !token.stopped })
            switch event {
            case .expired: break
            case .stopped: token.stop()
            case .unexpected:
                var byte: UInt8 = 1
                guard write(writer, &byte, 1) == 1 else { throw EnrollmentWait.runtime }
            }
            try denied { try LiveRename.waitForClientClose(waiting) }
            var byte: UInt8 = 0
            guard event == .expired || Socket.now < waiting.deadline,
                  recv(writer, &byte, 1, Int32(MSG_DONTWAIT)) == 0 else { throw EnrollmentWait.runtime }
        }
    }
}
