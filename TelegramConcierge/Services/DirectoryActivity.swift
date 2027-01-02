import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The manager owns the turn slot. Main reads its local value. Extras
/// expose one byte and a member UUID only for the life of a held flock.
/// A stale byte, the room board and supervisor intent cannot prove activity.
/// Behind them an extra says when nothing of it runs, not even what outlives
/// its turn (`nothingRuns`). The tile shows the turn alone.
final class DirectoryActivity: @unchecked Sendable {
    typealias State = ComputerDirectory.State
    private static let file = "directory-activity"
    private let lock: HostContext.LaunchLock
    private var state: State = .unknown
    @MainActor private var writer: ProfileFileLock?
    @MainActor private var quiet: UInt64?
    @MainActor static var failWithdrawalForTesting = false

    init(lock: HostContext.LaunchLock = .init()) { self.lock = lock }

    var admitted: Bool { current() != .unknown }

    func current() -> State {
        guard lock.tryRead() else { return .unknown }
        defer { lock.unlock() }
        return state
    }

    @MainActor func update(polling: Bool, working: Bool) {
        let next: State = polling ? (working ? .working : .free) : .unknown
        lock.write()
        state = next
        lock.unlock()
        guard AssistantProfile.isExtra else { return }
        guard polling, let member = MemberEntry.current, member.sidecar.role == "assistant",
              member.sidecar.profile == AssistantProfile.selectedName, member.held,
              InstanceLease.verifiedLocalOwner else { writer = nil; return }
        if writer == nil {
            guard member.verifiesCurrentProcess() else { return }
            let url = StoragePaths.dataRoot.appendingPathComponent(Self.file)
            do { writer = try PhonePrivateFile.lock(url, exclusive: true, create: true) }
            catch where AssistantChanges.passing(error) {
                // Somebody is looking at the file. Without another try this
                // assistant would read as unknown until its next turn.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self?.takeWriter()
                }
            } catch {}
        }
        guard let writer else { return }
        quiet = nil
        let bytes = Array((member.uuid + (working ? "W" : "F")).utf8)
        guard ftruncate(writer.fd, 0) == 0,
              bytes.withUnsafeBytes({ pwrite(writer.fd, $0.baseAddress!, $0.count, 0) }) == bytes.count
        else { self.writer = nil; return }
    }

    /// At this work generation (`UpgradeWork`) nothing of this extra runs. What begins later changes the generation, apart
    /// from a few short states (a message just being received, one that waits to be sent): there this can be as old as
    /// the monitor's last look. nil: something runs, or it can't be told.
    @MainActor func nothingRuns(at work: UInt64?) {
        guard let writer, work != quiet else { return }
        // Until what it said before is gone, each look tries again to take it back.
        guard !(adaCLIVersion.hasSuffix("-dev") && Self.failWithdrawalForTesting), ftruncate(writer.fd, 37) == 0 else { return }
        quiet = nil
        guard let work else { return }
        let bytes = Self.digits(work)
        if bytes.withUnsafeBytes({ pwrite(writer.fd, $0.baseAddress!, $0.count, 37) }) == bytes.count { quiet = work }
    }

    private static func digits(_ work: UInt64) -> [UInt8] { Array(String(format: "%016llx", work).utf8) }

    @MainActor private func takeWriter() {
        lock.read()
        let now = state
        lock.unlock()
        if writer == nil, now != .unknown { update(polling: true, working: now == .working) }
    }

    /// `quietAt`: for a decision, not for the tile. Free is then only one that says that nothing of it runs at this work
    /// generation.
    static func extra(_ owner: DirectoryIdentity, executable: String, quietAt work: UInt64? = nil) -> State {
        let state = observe(owner, executable: executable, quietAt: work)
        // An extra that never got as far as its lock reads as unknown here.
        guard state == .off || state == .unknown, ExtrasRunner.NotStarted.contains(owner.generation),
              UnleasedInstances.probe(owner.data) == .free else { return state }
        return .failed
    }

    private static func observe(_ owner: DirectoryIdentity, executable: String, quietAt work: UInt64?) -> State {
        do {
            let instance = owner.data.appendingPathComponent("instance.lock")
            let signal = owner.data.appendingPathComponent(file)
            guard try PhonePrivateFile.info(instance) != nil else { return try neverRan(owner, instance) ? .off : .unknown }
            guard let stamp = try PhoneEnrollmentOwners.held(instance, alone: true) else {
                // ENOENT, an owner in transition, and a failed probe are
                // inconclusive. Require an actual unlocked instance file.
                if try PhonePrivateFile.info(signal) != nil, try PhoneEnrollmentOwners.held(signal, alone: true) != nil { return .unknown }
                return try PhoneEnrollmentOwners.held(instance, alone: true) == nil ? .off : .unknown
            }
            guard let live = try PhoneEnrollmentOwners.held(signal, alone: true),
                  let bytes = try PhonePrivateFile.read(signal, limit: 53), bytes.count == 37 || bytes.count == 53,
                  let uuid = String(data: bytes.prefix(36), encoding: .utf8), MachineDirectory.validGeneration(uuid)
            else { return .unknown }
            let folder = MemberLeases.extraDirectory(owner.profile, generation: owner.generation)
            try PhonePrivateFile.inner(folder)
            let lease = folder.appendingPathComponent(uuid + ".lock")
            let side = folder.appendingPathComponent(uuid + ".json")
            guard let held = try PhoneEnrollmentOwners.held(lease, alone: true),
                  let data = try PhonePrivateFile.read(side, limit: 65536),
                  try LinkJSON.parse(bytes: Array(data), maximumBytes: 65536).members?.count == 10,
                  let s = try? JSONDecoder().decode(MemberLease.Sidecar.self, from: data),
                  s.role == "assistant", !s.recovery, s.profile == owner.profile, s.pid > 1, s.pid != getpid(),
                  ["daemon", "chat"].contains(s.sessionKind), MachineDirectory.validGeneration(s.incarnation),
                  s.releaseSequence == ReleaseSequence.compiled, s.executable.utf8.elementsEqual(executable.utf8),
                  s.processStartTime == ProcessIdentity.startTime(s.pid), ProcessIdentity.executable(s.pid) == s.executable,
                  try PhonePrivateFile.read(instance, limit: 128) == Data("\(s.pid) \(s.sessionKind)\n".utf8),
                  try PhoneEnrollmentOwners.held(instance, alone: true) == stamp, try PhoneEnrollmentOwners.held(lease, alone: true) == held,
                  try PhonePrivateFile.read(signal, limit: 53) == bytes, try PhoneEnrollmentOwners.held(signal, alone: true) == live
            else { return .unknown }
            switch bytes.dropFirst(36).first {
            case 87: return .working
            case 70: return work.map { bytes.dropFirst(37).elementsEqual(digits($0)) } ?? true ? .free : .working
            default: return .unknown
            }
        } catch { return .unknown }
    }

    /// An assistant makes its `instance.lock` when it starts for the first
    /// time. That it is missing proves nothing by itself: a start is under
    /// way for a while before that, and one that is switched on is about to
    /// be started. It is off only if it is switched off, nobody runs it, no
    /// update is in progress, and all of that could be read.
    private static func neverRan(_ owner: DirectoryIdentity, _ instance: URL) throws -> Bool {
        try PhonePrivateFile.directory(owner.data)
        guard UpgradeBarrier.current()?.isActive != true,
              let record = try AssistantRegistry.read(.live)?.record(owner.profile), record.generation == owner.generation,
              record.state == "active", record.addingOp == nil, record.removingOp == nil, !record.autostart,
              try ExtrasRunner.occupants(record).isEmpty else { return false }
        return try PhonePrivateFile.info(instance) == nil
    }
}
