import BrigliaLink
import Dispatch
import Foundation
#if os(macOS)
import Darwin
#endif

/// Optional local display evidence. The receiver must still check its owner
/// proof and entire roster (including revision and ordered generations) and
/// expire the sample 2.5 seconds from before requesting status. Publishing
/// it never renews that interval or establishes membership.
enum HostDisplayActivity {
    typealias Object = [String: Any]
    typealias Action = @Sendable () -> Void
    typealias Instant = ContinuousClock.Instant

    static func requested(_ object: Object) -> Bool {
        guard let value = object["display_activity_api"] else { return false }
        return HostUpdateRequest.integer(value) && (value as? NSNumber)?.stringValue == "1"
    }

    struct Owner: Equatable {
        let instance: String
        let image: Int
        let nonce: Data
        let pid: Int
        let root: Data

        init?(launch: (state: HostContext.State, hosted: Bool)?, isDefault: Bool,
              full: Bool, open: Bool, registered: Bool, pid: Int, root: String) {
            guard isDefault, full, open, registered, let (state, hosted) = launch, hosted,
                  HostContext.isInstanceID(state.instanceID), state.image > 0,
                  let nonce = state.nonce, !nonce.isEmpty, pid > 1, !root.isEmpty else { return nil }
            instance = state.instanceID
            image = state.image
            self.nonce = Data(nonce.utf8)
            self.pid = pid
            self.root = Data(root.utf8)
        }

        func matches(_ status: Object, generation: String) -> Bool {
            // HostStatus produces native facts. NSNumber casts alone would
            // also accept true as API 1, or 1 as a complete registry.
            func fact<T>(_ source: Object, _ key: String, _: T.Type) -> T? {
                guard let value = source[key], type(of: value) == T.self else { return nil }
                return value as? T
            }
            guard fact(status, "host_api", Int.self) == 1,
                  fact(status, "mode", String.self) == "full",
                  fact(status, "admission", String.self) == "open",
                  fact(status, "instance_id", String.self) == instance,
                  fact(status, "image", Int.self) == image, fact(status, "pid", Int.self) == pid,
                  let start = fact(status, "start_time", Int.self), start > 0,
                  let path = fact(status, "data_root", String.self), path.utf8.elementsEqual(root),
                  let owner = status["owner"] as? Object,
                  fact(owner, "kind", String.self) == "host",
                  let launch = fact(owner, "nonce", String.self), launch.utf8.elementsEqual(nonce),
                  let facts = status["assistants"] as? Object,
                  fact(facts, "registry", Bool.self) == true, fact(facts, "has_extras", Bool.self) == true,
                  fact(facts, "runner_api", Int.self) == 1,
                  fact(facts, "main_generation", String.self) == generation else { return false }
            return true
        }
    }

    struct Sample: Sendable {
        let generation: String
        let revision: Int64
        let extras: [[String: String]]

        var payload: Object {
            ["schema": 1, "main_generation": generation, "revision": revision, "extras": extras]
        }
    }

    struct Reader: Sendable {
        let registered: @Sendable () -> Bool
        let read: @Sendable () throws -> AssistantRegistry.Document?
        let executable: @Sendable () -> String
        let activity: @Sendable (DirectoryIdentity, String) -> DirectoryActivity.State

        private func roster() throws -> MachineDirectory.Roster {
            guard var document = try read(), ExtrasRunner.valid(document) else {
                throw MachineDirectory.Failure.unavailable
            }
            // Same legacy assignment and ordering as HostDisplayRoster.
            try MachineDirectory.assign(&document)
            return try MachineDirectory.roster(document)
        }

        func sample(allowed: () -> Bool) -> Sample? {
            guard allowed(), registered(), allowed(), let before = try? roster(),
                  let main = before.members.first, main.id == AssistantProfile.defaultName,
                  (2...8).contains(before.members.count), allowed() else { return nil }
            let path = executable()
            var extras: [[String: String]] = []
            for row in before.members.dropFirst() {
                guard allowed() else { return nil }
                let identity = DirectoryIdentity(profile: row.id, generation: row.generation,
                                                 main: main.generation, name: row.name)
                let state = activity(identity, path)
                extras.append(["id": row.id, "generation": row.generation, "state": state.rawValue])
            }
            // Swift String equality folds canonically equivalent spellings.
            guard allowed(), let after = try? roster(), before == after,
                  zip(before.members, after.members).allSatisfy({ LinkText.same($0.name, $1.name) }),
                  allowed(), registered(), allowed() else { return nil }
            return Sample(generation: main.generation, revision: before.revision, extras: extras)
        }
    }

    struct Session {
        let owner: Owner
        let current: @MainActor () -> Bool
        let reader: Reader
    }

    #if os(macOS)
    // The worker can only ask the lease's internally locked verifier.
    // A timed-out read must not retain the instance for a future check.
    private struct Instance: @unchecked Sendable {
        private weak var lease: InstanceLease?
        init(_ lease: InstanceLease) { self.lease = lease }
        var current: Bool { lease?.verifiesOwner(nonblocking: true) == true }
    }

    @MainActor private static func owner(_ manager: ConversationManager) -> Owner? {
        Owner(launch: HostContext.directoryLaunch, isDefault: AssistantProfile.isDefault,
              full: manager.runMode == .full,
              open: !HostQuit.shared.sealed && !manager.upgradeShutdown.exiting &&
                  manager.directoryActivity.admitted && (try? LiveRename.writer(manager)) != nil,
              registered: manager.ownsUpgradeWork && LiveEnrollment.owns(manager) &&
                  manager.upgradeOwner?.label == "daemon" && manager.upgradeMonitorTask?.isCancelled == false,
              pid: Int(getpid()), root: manager.appFolder.path)
    }

    /// The actor pins only existing in-memory admission. File and process
    /// checks, including verification of both local leases, run on the worker.
    /// `quietAt`: see `DirectoryActivity.extra`.
    @MainActor static func live(_ manager: ConversationManager, quietAt work: UInt64? = nil) -> Session? {
        guard let initial = owner(manager), let lease = manager.upgradeOwner,
              let image = LiveEnrollment.registeredImage, let member = MemberEntry.current,
              let writer = manager.settingsWriterStorage else { return nil }
        let ticket = writer.renameAdmission.ticket()
        let registration = LiveEnrollment.registration
        let monitor = manager.upgradeMonitorTask
        let activity = manager.directoryActivity
        let instance = Instance(lease)
        let reader = Reader(registered: {
            guard ticket.current, activity.admitted, monitor?.isCancelled == false,
                  MemberEntry.current === member, MemberEntry.generation == nil,
                  member.directory == MemberLeases.defaultDirectory(), SoloPublication.admitted,
                  UpgradeBarrier.current()?.isActive != true, FirstAddAdmission.executableIdentity == image,
                  instance.current,
                  let side = MemberLeases.readSidecar(member.sidecarURL),
                  side.role == "assistant", side.profile == AssistantProfile.defaultName,
                  side.sessionKind == "daemon", !side.recovery, !side.coordinator,
                  member.verifiesCurrentProcess() else { return false }
            return MemberEntry.current === member && member.held && ticket.current
        }, read: { try AssistantRegistry.read(.live) },
        executable: { UpgradeService.executableURL.path },
        activity: { DirectoryActivity.extra($0, executable: $1, quietAt: work) })
        return Session(owner: initial, current: { [weak lease] in
            ticket.current && owner(manager) == initial && manager.upgradeOwner === lease &&
                manager.settingsWriterStorage === writer && manager.upgradeMonitorTask == monitor &&
                registration === LiveEnrollment.registration && LiveEnrollment.registeredImage == image &&
                MemberEntry.current === member
        }, reader: reader)
    }
    #endif

    struct Runtime: Sendable {
        let now: @Sendable () -> Instant
        let arm: @Sendable (Instant, @escaping Action) -> Action
        let submit: @Sendable (@escaping Action) -> Void

        static let live = Runtime(now: { .now }, arm: { deadline, expire in
            let timer = Task.detached(priority: .userInitiated) {
                do { try await ContinuousClock().sleep(until: deadline, tolerance: .zero) }
                catch { return }
                expire()
            }
            return { timer.cancel() }
        }, submit: { work in DispatchQueue.global(qos: .userInitiated).async(execute: work) })
    }

    // Only the worker returns the slot once dispatched. A stalled read
    // disables further samples without holding up any more status replies.
    private static let slot = DispatchSemaphore(value: 1)
    private static func claim(_ slot: DispatchSemaphore) -> Bool { slot.wait(timeout: .now()) == .success }
    /// Its own, so that a slow display sample doesn't stand in for an answer that something depends on.
    private static let strictSlot = DispatchSemaphore(value: 1)

    private final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var waiter: CheckedContinuation<Sample?, Never>?
        private var finished = false

        var open: Bool { lock.withLock { !finished } }

        func install(_ continuation: CheckedContinuation<Sample?, Never>) -> Bool {
            lock.withLock {
                guard !finished else { return false }
                waiter = continuation
                return true
            }
        }

        func finish(_ result: Sample?) {
            let continuation = lock.withLock {
                finished = true
                defer { waiter = nil }
                return waiter
            }
            continuation?.resume(returning: result)
        }
    }

    @MainActor static func reply(session: () -> Session?, status: () -> Object,
                                 runtime: Runtime = .live) async -> Object {
        let deadline = runtime.now() + .milliseconds(50)
        guard !Task.isCancelled, claim(slot) else { return status() }
        guard let session = session(), !Task.isCancelled, runtime.now() < deadline else {
            slot.signal()
            return status()
        }

        let sample = await take(session, slot: slot, deadline: deadline, runtime: runtime)

        var reply = status()
        guard let sample, !Task.isCancelled, runtime.now() < deadline, session.current(),
              session.owner.matches(reply, generation: sample.generation),
              !Task.isCancelled, runtime.now() < deadline else { return reply }
        reply["display_activity"] = sample.payload
        return reply
    }

    /// The slot is taken already. It is free again when the read is over.
    private static func take(_ session: Session, slot: DispatchSemaphore, deadline: Instant, runtime: Runtime) async -> Sample? {
        let pending = Pending()
        let disarm = runtime.arm(deadline) { pending.finish(nil) }
        let sample: Sample? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard pending.install(continuation) else {
                    slot.signal()
                    continuation.resume(returning: nil)
                    return
                }
                runtime.submit { [reader = session.reader] in
                    let result = reader.sample { pending.open && runtime.now() < deadline }
                    slot.signal()
                    pending.finish(result)
                }
            }
        } onCancel: { pending.finish(nil) }
        disarm()
        return sample
    }

    #if os(macOS)
    /// Every other assistant is known, and nothing of it runs at this work generation, or it is off. Anything else is no.
    @MainActor static func othersAreFree(_ manager: ConversationManager, at work: UInt64) async -> Bool {
        guard let session = live(manager, quietAt: work), claim(strictSlot) else { return false }
        let sample = await take(session, slot: strictSlot, deadline: .now + .seconds(1), runtime: .live)
        guard let sample, session.current() else { return false }
        return sample.extras.allSatisfy { ["free", "off", "failed"].contains($0["state"]) }
    }
    #endif
}
