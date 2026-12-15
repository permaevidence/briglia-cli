import ArgumentParser
import Foundation

extension UpgradeIntentSelftest {
    /// The extra runs the private lab executable B. The repaired installation
    /// A has a release probe and reports its actual PID and argv on exec.
    func otherInstallation(_ point: String, killing: Bool) throws {
        let dir = StoragePaths.dataRoot.appendingPathComponent("shared-install")
        let exe = dir.appendingPathComponent("briglia")
        if killing {
            try registerExtra()
            let pair = try Fixture.pair(dir, sequence: 999, version: "9.9.21")
            let script = """
            #!/bin/sh
            case "$1" in
            __release-identity) echo '{"version":"9.9.21","sequence":999}' ;;
            --profile) echo "adopted $$ $0 $*" ;;
            *) exit 2 ;;
            esac

            """
            try PrivateStorage.writeAtomically(Data(script.utf8), to: pair.binary, mode: 0o700)
            var barrier = UpgradeBarrier.Record(id: UUID().uuidString.lowercased(), state: .stuck,
                targetVersion: pair.version, targetSequence: pair.sequence, openedAt: Date(),
                coordinator: .init(lease: "", pid: getpid(), processStartTime: ProcessIdentity.selfStartTime),
                participants: nil, committedBinarySHA256: nil, reason: UpgradeBarrier.repairMessage)
            barrier.executable = exe.path
            try UpgradeBarrier.writeBarrier(barrier)
            UpgradeJournal.killPoint(point)
            throw ExitCode(1)
        }

        let hosted = point == "repair-hosted"
        var env = HostContractLab.childEnvironment()
        env[AssistantProfile.experimentalKey] = "1"
        env["BRIGLIA_TEST_EXTRA_TIME"] = String(Self.instant)
        if hosted {
            env[HostContext.hostKey] = "mac-app/1"
            env[HostContext.nonceKey] = "lab-repair-11"
        }
        let args = ["--profile", "work", "__upgrade-intent-selftest", "--child"]
        let child = HostContractLab.Child([HostContractLab.selfPath] + args, environment: env)
        guard child.start() else { throw ExitCode(1) }
        defer { child.kill9() }
        guard HostContractLab.waitUntil(4, {
            guard let barrier = UpgradeBarrier.current(), let member = barrier.participants?.first,
                  let ack = UpgradeBarrier.readAck(member.lease) else { return false }
            return barrier.state == .stuck && member.profile == "work" && ack.barrierId == barrier.id
                && ack.incarnation == member.incarnation && ack.state == .parked
        }), let verified = UpgradeBarrier.identity(binary: exe, bundle: dir.appendingPathComponent(BundleCheck.bundleName))
        else { throw ExitCode(1) }
        var settings = UpgradeCoordinator.Settings()
        settings.executable = exe
        let lock = try UpgradeCoordinator.acquire().get()
        defer { lock.release() }
        try UpgradeCoordinator.acceptVerifiedReplacement(verified, settings: settings, version: "9.9.21", sequence: 999,
                                                          clock: { Self.instant })
        lock.release()
        let status = child.wait(7)
        guard UpgradeBarrier.current()?.state == .closed, UpgradeBarrier.validatedInstalled(executable: exe)?.sequence == 999
        else { throw ExitCode(1) }
        if hosted {
            let file = AssistantProfile.extraDataRoot("work").appendingPathComponent("host/exit.json")
            guard status == 75, !child.text.contains("adopted "), let record = HostContractLab.json(file),
                  record["reason"] as? String == "start_failed", record["nonce"] as? String == "lab-repair-11",
                  let detail = record["detail"] as? String, detail.contains("restart this assistant"),
                  detail.contains("riavvia questo assistente"), child.text.contains(detail) else { throw ExitCode(1) }
        } else {
            guard status == 0, child.text.contains("adopted \(child.pid) \(exe.path) \(args.joined(separator: " "))")
            else { throw ExitCode(1) }
        }
    }

    @MainActor func parkedMember(_ m: ConversationManager, member: MemberLease, generation: String, hosted: Bool) async throws {
        HostContext.adopt(headless: true)
        let owner = try InstanceLease.acquire(label: "repair-member").get()
        defer { owner.release() }
        let launched = UpgradeService.executableURL.path
        guard HostContext.isHosted == hosted, HostContext.image == 1, member.sidecar.executable == launched,
              var barrier = UpgradeBarrier.current(), barrier.state == .stuck, let shared = barrier.executable,
              shared != launched, m.upgradeExecutableForTesting == nil else { throw ExitCode(1) }
        barrier.participants = [.init(profile: "work", generation: generation, lease: member.uuid,
                                      incarnation: member.sidecar.incarnation, coordinator: false)]
        try UpgradeBarrier.writeBarrier(barrier)
        await m.upgradeMonitorTick(lease: member)
        guard m.admissionPaused, m.upgradeParkedFor == barrier.id else { throw ExitCode(1) }
        UpgradeBarrier.writeAck(.init(barrierId: barrier.id, incarnation: member.sidecar.incarnation,
            state: .parked, reason: nil, releaseSequence: ReleaseSequence.compiled), lease: member.uuid)
        guard await transportEventually(5, { UpgradeBarrier.current()?.state == .closed }) else { throw ExitCode(1) }
        // The coordinator may still hold its lock for the first tick.
        for _ in 0..<20 {
            await m.upgradeMonitorTick(lease: member)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw ExitCode(1)
    }
}
