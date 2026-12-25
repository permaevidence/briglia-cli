import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    /// Dedicated scratch child. The real turn owns the run, history and
    /// teardown. Only its model response is supplied locally.
    func enrollmentSection() async {
        unsetenv(AssistantProfile.experimentalKey)
        let fm = FileManager.default
        let paths = UpgradeBarrier.Paths.live
        let request = AssistantControl.CreateRequest(profile: "work", displayName: "Work",
                                                      homeFolder: scratch("first-home"), copyKeys: false)
        guard !CoordinationMode.active, SoloPublication.enter(),
              case .success(let owner) = InstanceLease.acquire(label: "daemon") else {
            check("enrollment starts solo with an instance lease", false)
            return
        }
        defer { owner.release() }
        let manager = ConversationManager()
        manager.isPolling = true
        manager.runMode = .full
        defer {
            manager.turnResponseForTesting = nil
            manager.isPolling = false
            AssistantControl.afterProvisionalForTesting = nil
            ProfileProvisioning.activateFaultForTesting = nil
            manager.sealUpgradeWork(exiting: false)
            MemberEntry.current?.release()
        }
        func solo() -> Bool {
            !CoordinationMode.active && MemberEntry.current == nil && owner.verifiesOwner()
                && manager.upgradeMonitorTask == nil && !UpgradeWork.shared.participating
                && !manager.admissionPaused && manager.assistantsMenuOperations == 0
                && !fm.fileExists(atPath: AssistantProfile.extraConfigRoot("work").path)
                && !fm.fileExists(atPath: AssistantProfile.extraDataRoot("work").path)
        }
        func refused(_ label: String, _ expected: EnrollmentWait) async {
            do {
                try await AssistantControl.create(request)
                check(label, false, "unexpected activation")
            } catch {
                check(label, (error as? EnrollmentWait) == expected && !AssistantRegistry.exists()
                      && MemberEntry.current == nil && manager.upgradeMonitorTask == nil, "\(error)")
            }
        }

        manager.startUpgradeMonitor()
        check("solo startup has no member or machine monitor", solo())
        await refused("an instance lease without a running manager cannot enroll",
                      .instances([.init(profile: AssistantProfile.defaultName, kind: .unleased)]))
        manager.activateUpgradeWorker(owner, kind: "daemon")
        let other = runChild(["profiles", "add", "work", "--name", "Work", "--home", request.homeFolder!.path], extra: ["BRIGLIA_TEST_ADD_ONLY": "1"])
        check("another process cannot enroll this running owner, and says where to add it", other.status != 0
              && other.out.contains("/newassistant") && other.out.contains("can't be done from here") && solo(), other.out)

        do {
            let original = InstanceLease.lockURL
            let moved = StoragePaths.dataRoot.appendingPathComponent("owner.moved")
            try fm.moveItem(at: original, to: moved)
            try fm.copyItem(at: moved, to: original)
            guard case .acquired(let replacement) = ProfileFileLock.take(original) else { throw EnrollmentWait.owner }
            await refused("a locked replacement with the same pid and label is not the owner", .owner)
            replacement.release()
            try fm.removeItem(at: original)
            try fm.createSymbolicLink(at: original, withDestinationURL: original)
            await refused("an uncheckable instance is never enrolled", .owner)
            try fm.removeItem(at: original)
            try fm.moveItem(at: moved, to: original)

            let update = try UpgradeCoordinator.acquire().get()
            await refused("ordinary update admission before its barrier excludes enrollment", .updating)
            update.release()
            guard let exclusive = SoloPublication.Exclusive() else { throw EnrollmentWait.updating }
            await refused("solo publication excludes enrollment", .updating)
            withExtendedLifetime(exclusive) {}
        } catch { check("owner and update fixtures", false, "\(error)"); return }

        do {
            guard let installer = try InstallPlacementLock.acquire(in: UpgradeService.installDir, timeout: 0) else {
                throw EnrollmentWait.installation
            }
            await refused("installer placement excludes enrollment", .installation)
            installer.release()
            let open = UpgradeBarrier.Record(id: "pending", state: .open, targetVersion: "9", targetSequence: 999,
                openedAt: Date(timeIntervalSince1970: 1_800_000_000),
                coordinator: .init(lease: "session", pid: getpid(), processStartTime: ProcessIdentity.selfStartTime),
                participants: nil, committedBinarySHA256: nil, reason: nil)
            try UpgradeBarrier.writeBarrier(open)
            await refused("an open barrier is left for its coordinator", .updating)
            check("live enrollment never runs startup recovery", UpgradeBarrier.current() == open)
            try fm.removeItem(at: paths.barrier)
            try Data("broken".utf8).write(to: paths.journal)
            await refused("an unresolved journal blocks first publication", .recovery)
            try fm.removeItem(at: paths.journal)
            let work = paths.root.appendingPathComponent("work.lock")
            try fm.createDirectory(at: work, withIntermediateDirectories: false)
            await refused("failure to join the shared work clock rolls back membership", .membership)
            try fm.removeItem(at: work)
            check("failed runtime preparation leaves the same solo worker", solo() && manager.ownsUpgradeWork)

            let badHome = StoragePaths.dataRoot.appendingPathComponent("not-a-folder")
            try Data("keep".utf8).write(to: badHome)
            var invalid = request
            invalid.homeFolder = badHome.appendingPathComponent("home")
            do {
                try await AssistantControl.create(invalid)
                check("a bad home cannot be provisioned", false)
            } catch {
                check("failure before registry publication removes only new roots",
                      solo() && (try? Data(contentsOf: badHome)) == Data("keep".utf8))
            }

            AssistantControl.afterProvisionalForTesting = { _ in
                await MainActor.run { manager.upgradeMonitorTask?.cancel() }
            }
            await refused("loss of the monitor rolls back instead of activating", .runtime)
            check("a cancelled monitor leaves no participant or extra", solo())

            AssistantControl.afterProvisionalForTesting = { _ in
                guard let member = MemberEntry.current else { throw EnrollmentWait.owner }
                try Data("broken".utf8).write(to: member.sidecarURL)
            }
            await refused("a lost member sidecar prevents activation", .membership)
            AssistantControl.afterProvisionalForTesting = nil
            check("membership loss removes both provisional roots", solo())

            ProfileProvisioning.activateFaultForTesting = { throw AssistantControl.ControlError("activation fault") }
            do {
                try await AssistantControl.create(request)
                check("activation fault refuses", false)
            } catch {
                check("activation failure restores solo without releasing the instance", solo()
                      && "\(error)".contains("activation fault") && manager.ownsUpgradeWork, "\(error)")
            }
            ProfileProvisioning.activateFaultForTesting = nil
        } catch { check("installation and rollback fixtures", false, "\(error)"); return }

        var response: CheckedContinuation<Void, Never>?
        manager.turnResponseForTesting = {
            await withCheckedContinuation { response = $0 }
            return ConversationManager.ToolAwareResponse(
                finalText: "offline answer", finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
                toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
                measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
                generatedFilePaths: [], subagentSessionEvents: [])
        }
        manager._testStartTurn(for: Message(role: .user, content: "enrollment turn",
                                            originChannel: ConversationManager.appChannelAddress))
        defer { response?.resume() }
        guard await HostContractLab.waitUntilAsync(10, { response != nil }),
              let run = manager.activeRunId, let task = manager.activeProcessingTask else {
            check("the offline turn reaches the model", false)
            return
        }
        let covered = S4Flag()
        AssistantControl.afterProvisionalForTesting = { name in
            let updateBlocked: Bool
            switch UpgradeCoordinator.acquire() {
            case .success(let lock): lock.release(); updateBlocked = false
            case .failure(let why): updateBlocked = why.reason == .busy
            }
            let installer = try InstallPlacementLock.acquire(in: UpgradeService.installDir, timeout: 0)
            let record = try AssistantRegistry.read(.live)?.record(name)
            let monitoring = await MainActor.run {
                manager.upgradeMonitorTask?.isCancelled == false && manager.enrollmentPending
            }
            covered.set(updateBlocked && installer == nil && SoloPublication.Exclusive() == nil
                        && record?.state == "adding" && monitoring && UpgradeWork.shared.participating
                        && MemberEntry.current?.verifiesCurrentProcess() == true && UnleasedInstances.findings().isEmpty)
        }
        do {
            try await AssistantControl.create(request)
            AssistantControl.afterProvisionalForTesting = nil
            guard let member = MemberEntry.current else { throw EnrollmentWait.membership }
            check("owner and runtime covered while both update paths and installation are excluded", covered.value)
            check("first extra activates once without interrupting the turn",
                  manager.activeRunId == run && manager.isTurnActive && !task.isCancelled
                  && manager.upgradeOwner === owner && owner.verifiesOwner() && manager.ownsUpgradeWork
                  && manager.coordinatorSettings(address: nil).ownLease === member
                  && member.sidecar.sessionKind == "daemon" && member.verifiesCurrentProcess()
                  && registry()?.records.count == 2 && registry()?.record("work")?.state == "active"
                  && MultiAssistant.context()?.peers.first?.profile == "work")

            let coordinator = try UpgradeCoordinator.acquire().get()
            defer { coordinator.release() }
            var barrier = UpgradeBarrier.Record(id: "first-extra", state: .open, targetVersion: "9", targetSequence: 999,
                openedAt: Date(), coordinator: .init(lease: "session", pid: getpid(), processStartTime: ProcessIdentity.selfStartTime),
                participants: [.init(profile: "default", generation: nil, lease: member.uuid,
                                     incarnation: member.sidecar.incarnation, coordinator: false)],
                committedBinarySHA256: nil, reason: nil)
            try UpgradeBarrier.writeBarrier(barrier)
            let busy = await HostContractLab.waitUntilAsync(10) {
                let ack = UpgradeBarrier.readAck(member.uuid)
                return ack?.state == .busy && ack?.incarnation == member.sidecar.incarnation
                    && ack?.reason == "a reply in progress"
            }
            check("the installed monitor reports the actual busy turn", busy && !manager.admissionPaused)
            response?.resume()
            response = nil
            await task.value
            let parked = await HostContractLab.waitUntilAsync(10) {
                UpgradeBarrier.readAck(member.uuid)?.state == .parked && manager.admissionPaused
            }
            check("the original turn finishes once before parking", parked && manager.activeRunId == nil
                  && manager.messages.filter { $0.content == "offline answer" }.count == 1)
            barrier.state = .cancelled
            try UpgradeBarrier.writeBarrier(barrier)
            let resumed = await HostContractLab.waitUntilAsync(10) { !manager.admissionPaused }
            check("cancel releases the same live member", resumed && MemberEntry.current === member
                  && member.verifiesCurrentProcess() && owner.verifiesOwner())
            coordinator.release()
            try await AssistantControl.create(.init(profile: "coder", displayName: "Coder",
                                                     homeFolder: scratch("second-home"), copyKeys: false))
            check("a subsequent add keeps the existing participant",
                  registry()?.record("coder")?.state == "active" && MemberEntry.current === member
                  && MemberLeases.users(member.directory, assistantsOnly: true).count == 1
                  && manager.upgradeMonitorTask?.isCancelled == false)
        } catch { check("busy enrollment and subsequent update", false, "\(error)") }
    }
}
