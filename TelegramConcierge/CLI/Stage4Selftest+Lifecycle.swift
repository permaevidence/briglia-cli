import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    /// Dedicated never-multi installation. The init and mirror children are
    /// the actual selected-profile commands. No runner, service or signal.
    func lifecycleSection() async throws {
        typealias Service = AssistantLifecycle
        typealias Op = AssistantOperation
        let paths = AssistantRegistry.Paths.live
        guard [paths.root, paths.machine, StoragePaths.configRoot, StoragePaths.dataRoot,
               AssistantProfile.extraDataRoot("probe"), AssistantProfile.extraConfigRoot("probe")].allSatisfy({
            $0.path.contains(Stage4Selftest.rootPrefix)
        }), !AssistantRegistry.exists() else { throw MachineDirectory.Failure.unavailable }
        unsetenv(AssistantProfile.experimentalKey)
        defer { setenv(AssistantProfile.experimentalKey, "1", 1) }
        guard !CoordinationMode.active, SoloPublication.enter() else { throw EnrollmentWait.owner }
        let owner = try InstanceLease.acquire(label: "daemon").get()
        defer { owner.release() }
        let manager = ConversationManager()
        manager.isPolling = true
        manager.runMode = .full
        manager.activateUpgradeWorker(owner, kind: "daemon")
        defer {
            manager.turnResponseForTesting = nil
            manager.isPolling = false
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
            AssistantControl.afterProvisionalForTesting = nil
        }
        let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let device = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let valid = S4Flag()
        valid.set(true)
        func phone(_ request: String, _ validity: PhoneRequestValidity = PhoneRequestValidity(),
                   pairing: Int64 = 7, wipe: Int64 = 2) -> Service.Access {
            let context = PhoneRequestContext(device: device, requestID: request, pairingGeneration: pairing,
                                              wipeGeneration: wipe, validity: validity)
            return .init(computer: computer, caller: .phone(context)) { _, key in valid.value && key == computer }
        }
        let local = Service.Access(computer: computer, caller: .local(installation: "scratch", caller: "starter")) {
            _, key in key == computer && valid.value
        }
        let directory = MachineDirectory(readMain: { .value(computer) })
        try KeychainHelper.save(key: ProviderProfiles.openaiModelKey, value: "main-model")
        _ = try directory.prepare()
        let input = MachineDirectory.Inputs(computer: computer, name: "Desk", creation: .available)
        let homes = scratch("personal")
        let started = S4Flag()
        func service(_ sample: MachineDirectory.Inputs? = nil) -> Service {
            var service = Service(directory: directory, inputs: { _ in sample ?? input })
            service.home = { homes.appendingPathComponent($0) }
            service.reconcile = { started.set(true) }
            service.removal.disableUnit = { _ in }
            service.removal.removePreferences = { _ in }
            service.stop = { _, _ in throw Service.Refusal(.stopFailed) }
            return service
        }
        func request(_ id: String, _ action: Op.Action, _ target: AssistantIdentity? = nil,
                     revision: Int64? = nil) throws -> Op {
            let view = try directory.build(input)
            return try Op(operationID: id, computer: computer, target: target ?? view.entries[0].identity,
                          revision: revision ?? view.revision, action: action)
        }

        let solo = try request("solo", .edit(name: "Main", character: .mango))
        var aborting = service()
        aborting.checkpoint = { if $0 == .beforePublication { throw Service.Interrupted() } }
        let before = try request("before", .edit(name: "Unpublished", character: .hugo))
        let interruptedEdit = try await aborting.apply(before, access: local)
        let aborted = try await service().apply(before, access: local)
        check("prepared alone proves no success and cannot execute again",
              interruptedEdit.code == .unavailable && aborted.code == .failed && !CoordinationMode.active &&
              AssistantName.current() == AssistantName.defaultName)
        let renamed = try await service().apply(solo, access: local)
        check("solo edit keeps simple update mode and mirrors the spelling",
              renamed.code == .applied && !CoordinationMode.active && AssistantName.current() == "Main")
        let first = try request("first", .create(name: "Office", character: .ginger, choice: nil))
        let second = try request("race", .create(name: "Second", character: .tofu, choice: nil))
        let competing = S4Flag()
        let contender = service()
        let deniedHost = MachineDirectory.Inputs(computer: computer, name: "Desk", creation: .updateHost)
        let blockedView = try directory.build(deniedHost)
        let blocked = try Op(operationID: "host", computer: computer, target: first.target,
                             revision: blockedView.revision, action: second.action)
        let hostRefusal = try await service(deniedHost).apply(blocked, access: local)
        check("old host cannot add or enable coordination", hostRefusal.code == .updateHost && !CoordinationMode.active)
        let activeFirst = try request("first", first.action)
        let activeSecond = try request("race", second.action)
        AssistantControl.afterProvisionalForTesting = { profile in
            let result = try await contender.apply(activeSecond, access: local)
            let doc = try AssistantRegistry.read(.live)
            competing.set(result.code == .busy && doc?.record(profile)?.state == "adding" && doc?.records.count == 2)
        }

        var resume: CheckedContinuation<Void, Never>?
        manager.turnResponseForTesting = {
            await withCheckedContinuation { resume = $0 }
            return ConversationManager.ToolAwareResponse(
                finalText: "offline answer", finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
                toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
                measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
                generatedFilePaths: [], subagentSessionEvents: [])
        }
        manager._testStartTurn(for: Message(role: .user, content: "local lifecycle check",
                                            originChannel: ConversationManager.appChannelAddress))
        defer { resume?.resume() }
        guard await HostContractLab.waitUntilAsync(10, { resume != nil }),
              let run = manager.activeRunId, let task = manager.activeProcessingTask else { throw EnrollmentWait.runtime }
        var interrupted = service()
        interrupted.checkpoint = { if $0 == .afterPublication { throw Service.Interrupted() } }
        let lost = try await interrupted.apply(activeFirst, access: phone("transport-a"))
        AssistantControl.afterProvisionalForTesting = nil
        let envelope = try activeFirst.request(id: "transport-b", pairing: 7)
        let retry = try Op(request: envelope, assistant: computer, pairing: 7)
        let created = try await service().apply(retry, access: phone("transport-b"))
        let extra = created.target
        let answer = try AssistantOperationResult(reply: created.reply(to: envelope), for: envelope, assistant: computer, pairing: 7)
        guard created.code == .applied, let original = registry()?.record(extra.id) else { throw EnrollmentWait.membership }
        check("busy live first add, concurrent contender and lost publication reply",
              competing.value && lost.code == .unavailable && answer == created && started.value &&
              original.generation == extra.generation && original.autostart && original.bot.current == nil &&
              registry()?.records.count == 2 && manager.activeRunId == run && !task.isCancelled &&
              MemberEntry.current?.verifiesCurrentProcess() == true && registry()?.record("default")?.character == "mango")
        check("child inherits main AI with a shared binding and no bot",
              secrets(extra.id)[ProviderProfiles.openaiModelKey] as? String == "main-model" &&
              secrets(extra.id)[ProviderAccounts.bindingKey] != nil && secrets(extra.id)[KeychainHelper.telegramBotTokenKey] == nil)
        resume?.resume()
        resume = nil
        await task.value

        valid.set(false)
        let denied = try await service().apply(activeFirst, access: phone("another"))
        valid.set(true)
        var unreadable = service()
        unreadable.directory.readMain = { .unreadable }
        let unavailable = try await unreadable.apply(activeFirst, access: phone("unreadable"))
        var wrongComputer = service()
        wrongComputer.directory.readMain = { .value(device) }
        let wrongKey = try await wrongComputer.apply(activeFirst, access: phone("changed-key"))
        check("a durable success cannot substitute for current computer identity",
              !unavailable.code.ok && wrongKey.code == .stale)
        let mutated = try request("first", .create(name: "Other", character: .tofu, choice: nil))
        let collision = try await service().apply(mutated, access: phone("new"))
        let otherPair = try await service().apply(activeFirst, access: phone("new", pairing: 8))
        let otherWipe = try await service().apply(activeFirst, access: phone("new", wipe: 3))
        let otherCaller = try await service().apply(activeFirst, access: local)
        check("receipt lookup requires live rights and immutable content scoped to the caller",
              denied.code == .revoked && collision.code == .conflict && otherPair.code == .stale &&
              otherWipe.code == .stale && otherCaller.code == .stale)
        let old = try await service().apply(activeSecond, access: local)
        let taken = try await service().apply(request("dup", .create(name: "OFFICE", character: .hugo, choice: nil)), access: local)
        let used = try await service().apply(request("used", .edit(name: nil, character: .mango), extra), access: local)
        let changed = try AssistantIdentity(id: extra.id, generation: first.target.generation, key: nil)
        let stale = try await service().apply(request("wrong", .delete(confirmedName: "Office"), changed), access: local)
        let known = try AssistantIdentity(id: extra.id, generation: extra.generation, key: device)
        let missing = try await service().apply(request("known", .edit(name: nil, character: .tofu), known), access: local)
        check("old revision, duplicate name, character, generation and missing key refuse",
              old.code == .stale && taken.code == .nameTaken && used.code == .characterTaken &&
              stale.code == .stale && missing.code == .stale && registry()?.record(extra.id) == original)
        check("main deletion remains impossible", (try? request("main", .delete(confirmedName: "Main"))) == nil)

        let validity = PhoneRequestValidity()
        var revoked = service()
        revoked.checkpoint = { if $0 == .beforePublication { validity.revoke() } }
        let late = try request("late", .create(name: "Study", character: .tofu, choice: nil))
        let lateResult = try await revoked.apply(late, access: phone("late", validity))
        let lateRetry = try await service().apply(late, access: phone("late-again"))
        check("late revocation rolls back initialized provisional state and persists the refusal",
              lateResult.code == .revoked && lateRetry.code == .revoked && registry()?.records.count == 2)

        let basis = String(repeating: "a", count: 64)
        let selected = try PickerSelection(provider: "openai", model: "different", effort: .high)
        let choice = try Op.Choice(basis: basis, selection: selected)
        let chosen = try request("selected", .create(name: "Study", character: .tofu, choice: choice))
        let model = try PickerModel(id: "different", label: "Different", efforts: [.high], defaultEffort: .high)
        let provider = try PickerProvider(id: "openai", label: "OpenAI", model: model.id, effort: .high, models: [model])
        let snapshot = try PickerSnapshot(context: .init(computer: computer, target: first.target, basis: basis),
                                          providers: [provider], active: provider.id)
        var explicit = service()
        explicit.choose = { _, _ in
            Service.Selection(snapshot: snapshot, listing: nil, project: { main in
                var selected = main
                selected[ProviderProfiles.openaiModelKey] = model.id
                return selected
            }, stillCurrent: {})
        }
        let sibling = try await explicit.apply(chosen, access: local)
        guard sibling.code == .applied else { throw EnrollmentWait.membership }
        check("explicit choice committed before activation, first extra unchanged",
              secrets(sibling.target.id)[ProviderProfiles.openaiModelKey] as? String == "different" &&
              secrets(extra.id)[ProviderProfiles.openaiModelKey] as? String == "main-model")
        let rename = try request("edit", .edit(name: "Café", character: .hugo), extra)
        let edit = try await service().apply(rename, access: local)
        check("offline owner mirrors the exact generation with one revision",
              edit.code == .applied && registry()?.record(extra.id)?.character == "hugo" &&
              secrets(extra.id)[KeychainHelper.assistantNameKey] as? String == "Café")
        let wrongName = try request("bytes", .delete(confirmedName: "Cafe\u{301}"), extra)
        let mismatch = try await service().apply(wrongName, access: local)
        check("canonically equal confirmation with different bytes refuses", mismatch.code == .stale)
        guard let row = registry()?.record(extra.id), let peer = registry()?.record(sibling.target.id),
              let room = try AssistantRoom.current() else { throw EnrollmentWait.membership }
        let folder = homes.appendingPathComponent(extra.id)
        let keep = folder.appendingPathComponent("keep")
        let bytes = Data("personal".utf8)
        try bytes.write(to: keep)
        let peerStore = AssistantProfile.extraConfigRoot(peer.name).appendingPathComponent("secrets.json")
        func permissions(_ file: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        }
        let peerMode = try permissions(peerStore)
        let otherSettings = try Data(contentsOf: peerStore)
        let mainSettings = try Data(contentsOf: HostStoredState.settingsFile)
        let config = AssistantProfile.extraConfigRoot(extra.id)
        let data = AssistantProfile.extraDataRoot(extra.id)
        let leases = MemberLeases.extraDirectory(extra.id, generation: extra.generation)
        let worker = try MemberLease.create(in: leases, role: "assistant", sessionKind: "daemon", profile: extra.id)
        defer { worker.release() }
        let recipient = try AssistantRoom(record: row, registry: paths, dataRoot: data, lease: worker)
        let authored = try recipient.send(to: ["Main"], text: "retained", wake: false, key: "authored")
        let queued = try room.send(to: ["Café", "Study"], text: "waiting", wake: false, key: "queued")
        let waiting = try recipient.pending()
        check("working recipient has mail", waiting.messages.contains { $0.id == queued.id })

        let unsafe = try await service().apply(request("unsafe", .edit(name: "Else", character: nil), extra), access: local)
        let routed = S4Flag()
        var route = service()
        route.liveRename = { command, _ in
            routed.set(command.operation.target == extra && command.lease.uuid == worker.uuid)
            throw Service.Refusal(.busy)
        }
        let refusedOwner = try await route.apply(request("owner", .edit(name: "Else", character: nil), extra), access: local)
        check("live rename honors the captured owner's refusal without offline fallback",
              routed.value && refusedOwner.code == .busy && registry()?.record(extra.id) == row)
        // As after an update: it still runs the version from before.
        let release = worker.sidecar.releaseSequence
        try worker.update { $0.releaseSequence = release - 1 }
        let older = try await service().apply(request("older", .edit(name: "Else", character: nil), extra), access: local)
        try worker.update { $0.releaseSequence = release }
        check("an assistant that still runs the version from before an update has to be restarted first",
              older.code == .restartFirst && registry()?.record(extra.id) == row)
        try AssistantControl.setAutostart(extra.id, false, registryPaths: paths)
        let disabled = try await service().apply(request("off", .delete(confirmedName: "Café"), extra), access: local)
        check("failed stop restores individual Off", disabled.code == .stopFailed && registry()?.record(extra.id)?.autostart == false)
        try AssistantControl.setAutostart(extra.id, true, registryPaths: paths)
        let failedOp = try request("stop-failed", .delete(confirmedName: "Café"), extra)
        let stopped = try await service().apply(failedOp, access: local)
        var falseStop = service()
        falseStop.stop = { _, check in try check() }
        let held = try await falseStop.apply(request("lease", .delete(confirmedName: "Café"), extra), access: local)
        check("live rename needs owner, failed or unconfirmed stop preserves enabled row and mail",
              unsafe.code == .busy && stopped.code == .stopFailed && held.code == .stopFailed &&
              registry()?.record(extra.id)?.autostart == true && registry()?.record(extra.id)?.state == "active" &&
              (try? recipient.pending().messages) == waiting.messages && FileManager.default.fileExists(atPath: config.path))

        let revokeDelete = PhoneRequestValidity()
        var losing = service()
        losing.stop = { _, check in try check(); revokeDelete.revoke() }
        let refused = try await losing.apply(request("lost", .delete(confirmedName: "Café"), extra),
                                             access: phone("lost", revokeDelete))
        check("revocation during stop prevents deletion and re-arms", refused.code == .revoked &&
              registry()?.record(extra.id)?.autostart == true && registry()?.record(extra.id)?.state == "active")
        let deletion = try request("delete", .delete(confirmedName: "Café"), extra)
        let runner = try ExtrasRunner.directory(paths)
        try ExtrasRunner.edit(runner, initialize: true) { slots in
            for record in [row, peer] {
                let ticket = ExtrasRunner.Ticket(scope: "test", runner: String(repeating: "a", count: 32),
                    mainGeneration: first.target.generation, profile: record.name, generation: record.generation,
                    id: String(repeating: record.name == row.name ? "b" : "c", count: 32))
                slots[record.name] = .init(ticket: ticket)
            }
        }
        let frozen = S4Flag()
        var deleting = service()
        deleting.stop = { target, check in
            try check()
            guard let doc = try AssistantRegistry.read(paths) else { throw EnrollmentWait.membership }
            frozen.set(target == extra && doc.record(extra.id)?.state == "removing" &&
                       ExtrasRunner.enabled(doc).map(\.name) == [peer.name])
            worker.release()
        }
        deleting.checkpoint = { if $0 == .afterConfirmation { throw Service.Interrupted() } }
        let sealed = try await deleting.apply(deletion, access: phone("delete-a"))
        check("durable stop decision fences the exact generation and keeps files until cleanup",
              frozen.value && sealed.code == .unavailable && registry()?.lifecycle?.phase == .erasing &&
              FileManager.default.fileExists(atPath: config.path))
        let moved = config.deletingLastPathComponent().appendingPathComponent("held-config")
        try FileManager.default.moveItem(at: config, to: moved)
        try PrivateStorage.ensureDirectory(config)
        let unexpected = config.appendingPathComponent("do-not-remove")
        try bytes.write(to: unexpected)
        let uncertain = try await service().apply(deletion, access: phone("substitution"))
        check("a changed private root cannot inherit the prior confirmation",
              uncertain.code == .unavailable && (try? Data(contentsOf: unexpected)) == bytes &&
              registry()?.lifecycle?.phase == .erasing)
        try FileManager.default.removeItem(at: config)
        try FileManager.default.moveItem(at: moved, to: config)
        var partial = service()
        partial.checkpoint = { if $0 == .afterFirstRoot { throw Service.Interrupted() } }
        let mid = try await partial.apply(deletion, access: phone("delete-b"))
        let done = try await service().apply(deletion, access: phone("delete-c"))
        let remainingSlots = try ExtrasRunner.workers(in: runner)
        check("only the deleted launch reservation retires", remainingSlots?[extra.id] == nil &&
              remainingSlots?[peer.name]?.ticket.generation == peer.generation)
        check("resume after partial cleanup never stops twice, removes only private roots",
              mid.code == .unavailable && done.code == .applied && registry()?.record(extra.id) == nil &&
              !FileManager.default.fileExists(atPath: config.path) && !FileManager.default.fileExists(atPath: data.path) &&
              (try? Data(contentsOf: keep)) == bytes && (try? Data(contentsOf: peerStore)) == otherSettings &&
              peerMode != nil && (try? permissions(peerStore)) == peerMode &&
              registry()?.record(peer.name) == peer && (try? Data(contentsOf: HostStoredState.settingsFile)) == mainSettings)
        let drops = try room.drops()
        let shared = try room.read()
        let peerLease = try MemberLease.create(in: MemberLeases.extraDirectory(peer.name, generation: peer.generation),
                                                role: "assistant", sessionKind: "daemon", profile: peer.name)
        defer { peerLease.release() }
        let peerRoom = try AssistantRoom(record: peer, registry: paths, dataRoot: AssistantProfile.extraDataRoot(peer.name),
                                         lease: peerLease)
        let siblingMail = try peerRoom.pending()
        check("authored messages survive, only deleted recipient mail drops",
              shared.messages.contains { $0.id == authored.id && $0.text == "retained" } &&
              drops.contains { $0.id == queued.id && $0.recipient.id.generation == extra.generation && $0.reason == .deleted } &&
              siblingMail.messages.contains { $0.id == queued.id })
        let again = try request("again", .create(name: "Café", character: .hugo, choice: nil))
        let replacement = try await service().apply(again, access: local)
        let echoed = try await service().apply(deletion, access: phone("delete-d"))
        let oldTarget = try await service().apply(request("old", .delete(confirmedName: "Café"), extra), access: local)
        check("same name is independent, delete replay preserves replacement",
              replacement.code == .applied && replacement.target.generation != extra.generation &&
              replacement.target.id != extra.id && echoed == done && oldTarget.code == .stale &&
              registry()?.record(replacement.target.id)?.generation == replacement.target.generation)
        for character in [AssistantCharacter.bree, .ginger, .domino, .rigatoni, .verdi] {
            let add = try request("add-" + character.rawValue, .create(name: "Slot " + character.rawValue,
                                                                     character: character, choice: nil))
            let result = try await service().apply(add, access: local)
            check("available character " + character.rawValue, result.code == .applied)
        }
        let ninth = try await service().apply(request("ninth", .create(name: "Ninth", character: .bree, choice: nil)),
                                              access: local)
        check("eight including main is the limit", ninth.code == .full && registry()?.records.count == 8)
        let operations = paths.machine.appendingPathComponent("assistant-operations")
        let files = try FileManager.default.contentsOfDirectory(at: operations, includingPropertiesForKeys: nil)
        let receipts = try files.filter { $0.pathExtension == "json" }.map { try Data(contentsOf: $0) }
        let deleteDigest = RuntimeFS.sha256(Data(deletion.json.encoded().utf8))
        check("one logical delete receipt across transports, no raw names or settings",
              receipts.filter { $0.range(of: Data(deleteDigest.utf8)) != nil }.count == 1 &&
              receipts.allSatisfy { $0.range(of: Data("Café".utf8)) == nil && $0.range(of: Data("main-model".utf8)) == nil })
    }
}
