import BrigliaLink
import Foundation

extension Stage4Harness {
    /// Hold only the worker at the existing pre-rename seam. Every test
    /// releases it and joins the original task before touching the next fixture.
    func mainIdentityRaces(_ owner: DirectoryObservations.Owner, _ manager: ConversationManager,
                           _ lease: InstanceLease, _ original: Data) async throws {
        let settings = HostStoredState.settingsFile
        let caller = AssistantLifecycle.Caller.local(installation: "scratch", caller: "local")
        func request() -> MainIdentity.LocalCreation {
            .init(caller: caller, operationID: "race") { _, _ in true }
        }
        let fm = FileManager.default
        let before = try PhonePublicIdentity.stored(in: StoragePaths.configRoot).stamp()
        for step in ["cancel", "disconnect", "owner", "pause", "upgrade", "recovery", "manager"] {
            let atCommit = AsyncStream<Bool>.makeStream()
            let proceed = DispatchSemaphore(value: 0)
            let timedOut = S4Flag()
            HostDir.beforeFinalLookForTesting = { target in
                guard target == settings.lastPathComponent else { return }
                atCommit.continuation.yield(true)
                if proceed.wait(timeout: .now() + 10) != .success { timedOut.set(true) }
            }
            let active = request()
            let writing = Task { @MainActor in
                defer { atCommit.continuation.finish() }
                return try? await owner.provisionForLocalCreation(active)
            }
            var events = atCommit.stream.makeAsyncIterator()
            guard await events.next() == true else {
                proceed.signal()
                _ = await writing.value
                throw EnrollmentWait.runtime
            }
            let instance = InstanceLease.lockURL
            let moved = instance.appendingPathExtension("original")
            do {
                switch step {
                case "cancel":
                    let second = try? await owner.provisionForLocalCreation(request())
                    check("overlapping admission cannot return an uncommitted key",
                          second == nil && manager.mainIdentityRequest === active)
                    check("QR asks must retry while provisioning", manager.phoneOperationRefusal?.code == "busy")
                    writing.cancel()
                case "disconnect": active.cancel()
                case "owner":
                    try fm.moveItem(at: instance, to: moved)
                    try fm.copyItem(at: moved, to: instance)
                case "pause":
                    manager.pauseAdmission()
                case "upgrade":
                    manager.upgradeStarting = true
                    manager.upgradeStarting = false
                case "recovery":
                    manager.startupRecoveryDone = false
                    manager.startupRecoveryDone = true
                default: LiveEnrollment.register(manager, kind: "daemon")
                }
            } catch {
                proceed.signal()
                _ = await writing.value
                throw error
            }
            proceed.signal()
            let result = await writing.value
            HostDir.beforeFinalLookForTesting = nil
            if step == "pause" { manager.resumeAdmission() }
            if step == "owner" {
                try fm.removeItem(at: instance)
                try fm.moveItem(at: moved, to: instance)
            }
            check("withdrawal before rename (\(step))", result == nil && !timedOut.value &&
                  (try? Data(contentsOf: settings)) == original && manager.mainIdentityRequest == nil &&
                  !manager.enrollmentPending && !manager.settingsWriter.gate.isHeld && lease.verifiesOwner())
        }
        let retained = try? await owner.provisionForLocalCreation(request())
        check("old registration cannot be reused", retained == nil &&
              (try? PhonePublicIdentity.stored(in: StoragePaths.configRoot).stamp()) == before)
        let current = try DirectoryObservations.Owner(manager)
        HostDir.failReplaceFlushForTesting = { $0 == settings.lastPathComponent }
        let uncertain = try? await current.provisionForLocalCreation(request())
        let unconfirmed = try? await current.provisionForLocalCreation(request())
        HostDir.failReplaceFlushForTesting = nil
        let visible = try Data(contentsOf: settings)
        let recovered = try await current.provisionForLocalCreation(request())
        check("ambiguous durability returns no proof and never rotates on retry",
              uncertain == nil && unconfirmed == nil && visible != original && visible == (try? Data(contentsOf: settings)) &&
              recovered == (try? PhonePublicIdentity.stored(in: StoragePaths.configRoot).readOwn()))

        // Reset the private fixture between independent creation histories.
        var foreign = try ProviderAccounts.decode(original)
        foreign[KeychainHelper.phoneLinkKeyKey] = String(repeating: "3", count: 64)
        let replaced = try JSONEncoder().encode(foreign)
        try PhonePrivateFile.write(replaced, settings)
        let mismatch = try? await current.provisionForLocalCreation(request())
        check("changed physical key cannot replace the remembered identity",
              mismatch == nil && (try? Data(contentsOf: settings)) == replaced)
        try PhonePrivateFile.write(original, settings)
        let lost = try? await current.provisionForLocalCreation(request())
        check("no second key before first directory publication", lost == nil && (try? Data(contentsOf: settings)) == original)
        LiveEnrollment.register(manager, kind: "daemon")
        let next = try DirectoryObservations.Owner(manager)
        let a = Task { @MainActor in try? await next.provisionForLocalCreation(request()) }
        let b = Task { @MainActor in try? await next.provisionForLocalCreation(request()) }
        let answers = [await a.value, await b.value].compactMap { $0 }
        let stored = try PhonePublicIdentity.stored(in: StoragePaths.configRoot).readOwn()
        check("all successful overlapping requests agree with disk",
              !answers.isEmpty && answers.allSatisfy { $0 == stored } && manager.phoneLink == nil)
        try PhonePrivateFile.write(original, settings)
        LiveEnrollment.register(manager, kind: "daemon")
        let late = try DirectoryObservations.Owner(manager)
        let disconnected = request()
        HostDir.failReplaceFlushForTesting = { target in
            if target == settings.lastPathComponent { disconnected.cancel() }
            return false
        }
        let withheld = try? await late.provisionForLocalCreation(disconnected)
        HostDir.failReplaceFlushForTesting = nil
        let winner = try PhonePublicIdentity.stored(in: StoragePaths.configRoot).readOwn()
        let retry = try await late.provisionForLocalCreation(request())
        check("disconnect after rename withholds proof and leaves the winner intact", withheld == nil && retry == winner)
        try PhonePrivateFile.write(original, settings)
        LiveEnrollment.register(manager, kind: "daemon")
    }
}
