import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Display only, including on installations with no paired phone. The Mac
/// must independently pin the responder's CDHash and verify live adoption
/// and process identity. Neither a row nor its absence establishes phone
/// identity, deletion or authority. The revision is diagnostic only.
struct HostDisplayRoster {
    static let verb = "assistant-roster"
    static let maximumBytes = 16_384
    typealias Registration = @Sendable () -> String?

    let isCurrent: () -> Bool
    let registered: () -> String?
    let read: () throws -> AssistantRegistry.Document?

    struct AI: Equatable {
        let label: String
        let effort: String
    }
    /// The AI each of these assistants uses, as far as it can be read now.
    var ai: ([String]) -> [String: AI] = { _ in [:] }

    /// The generation this `setup-api` session was admitted for. Read only:
    /// never initialize a solo identity or acquire a replacement lease.
    static func registration() -> String? {
        let profile = AssistantProfile.selectedName
        guard SoloPublication.admitted, UpgradeBarrier.current()?.isActive != true else { return nil }
        if let member = MemberEntry.current {
            guard member.sidecar.role == "session", member.sidecar.sessionKind == "setup-api",
                  !member.sidecar.recovery, member.directory == MemberLeases.directory(
                    profile: profile, generation: MemberEntry.generation),
                  member.verifiesCurrentProcess() else { return nil }
        } else if AssistantProfile.isExtra || CoordinationMode.active { return nil }

        do {
            var directory: AssistantRegistry.Document
            if let registry = try AssistantRegistry.read(.live) {
                guard MemberEntry.current != nil else { return nil }
                directory = registry
            } else {
                guard AssistantProfile.isDefault else { return nil }
                directory = try MachineDirectory.solo(.live, name: AssistantName.defaultName, initialize: false)
            }
            try MachineDirectory.assign(&directory)
            guard let row = directory.record(profile), row.state == "active",
                  row.addingOp == nil, row.removingOp == nil,
                  MemberEntry.generation == (AssistantProfile.isDefault ? nil : row.generation) else { return nil }
            return row.generation
        } catch { return nil }
    }

    static func live(registration: @escaping Registration) -> Self {
        // Pin the original session. The registration also supports solo
        // installations, so require a lease and registry here independently.
        let session = MemberEntry.current
        return Self(isCurrent: {
            guard let session, MemberEntry.current === session else { return false }
            return AssistantRegistry.presence(.live) == .present
        }, registered: registration, read: { try AssistantRegistry.read(.live) },
        ai: { ProviderAccounts.stores($0).compactMapValues(RoutePicker.running) })
    }

    static func matches(_ command: SetupAPI, arguments: [String], profile: String) -> Bool {
        LinkText.same(profile, AssistantProfile.defaultName) && command.extra.isEmpty
            && LinkText.same(command.verb, verb)
            && arguments.elementsEqual(["setup-api", verb], by: LinkText.same)
    }

    private static func canAnswer(_ fd: Int32) -> Bool {
        guard fd > STDERR_FILENO else { return false }
        let descriptor = fcntl(fd, F_GETFD)
        let flags = fcntl(fd, F_GETFL)
        var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return descriptor >= 0 && descriptor & FD_CLOEXEC != 0 && flags >= 0 && flags & O_ACCMODE == O_WRONLY
            && poll(&item, 1, 0) == 1 && item.revents == Int16(POLLOUT)
    }

    struct Projection {
        let payload: [String: Any]
        /// The list itself, without the AI names. They can change at any
        /// moment, and neither the revision nor a second look covers them.
        let bytes: Data

        init(_ document: AssistantRegistry.Document, generation: String,
             ai: ([String]) -> [String: AI] = { _ in [:] }) throws {
            guard document.version == 1 else { throw MachineDirectory.Failure.damaged }
            // These validate the entire registry, including the closed ID,
            // generation and character sets, exact names and pending changes.
            var copy = document
            try MachineDirectory.assign(&copy)
            let roster = try MachineDirectory.roster(copy)
            guard let main = roster.members.first, main.id == AssistantProfile.defaultName,
                  LinkText.same(main.generation, generation) else { throw MachineDirectory.Failure.stale }
            var members = roster.members.map {
                ["id": $0.id, "generation": $0.generation, "character": $0.character.rawValue,
                 "name_b64": Data($0.name.utf8).base64EncodedString()]
            }
            func encoded(_ payload: [String: Any]) throws -> Data {
                try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
            }
            bytes = try encoded(["schema": 1, "ok": true, "revision": roster.revision, "members": members])
            let known = ai(roster.members.map(\.id))
            for (index, member) in roster.members.enumerated() {
                guard let now = known[member.id], (1...200).contains(now.label.utf8.count) else { continue }
                members[index]["ai_b64"] = Data(now.label.utf8).base64EncodedString()
                // A plain word. Anything else in the settings is not repeated.
                if (1...16).contains(now.effort.utf8.count), now.effort.utf8.allSatisfy({ (97...122).contains($0) }) {
                    members[index]["effort"] = now.effort
                }
            }
            payload = ["schema": 1, "ok": true, "revision": roster.revision, "members": members]
            // Only emit adds the optional 40-digit responder hash and LF.
            let overhead = ",\"responder_cdhash\":\"\"".utf8.count + 40 + 1
            guard try encoded(payload).count + overhead <= HostDisplayRoster.maximumBytes else { throw MachineDirectory.Failure.full }
        }
    }

    private func registration() -> String? {
        guard AssistantProfile.isDefault, !Task.isCancelled, isCurrent(),
              let generation = registered(), isCurrent() else { return nil }
        return generation
    }

    private func observe(_ generation: String, ai: ([String]) -> [String: AI] = { _ in [:] }) throws -> Projection {
        guard let document = try read() else { throw MachineDirectory.Failure.unavailable }
        return try Projection(document, generation: generation, ai: ai)
    }

    func handle(_ command: SetupAPI, arguments: [String], input: Int32, answer: SetupAPI.ProtectedAnswer) -> Int32? {
        let unavailable: [String: Any] = ["schema": 1, "ok": false,
                                          "error": ["code": "unavailable", "message": "Assistant roster unavailable."]]
        guard Self.canAnswer(answer.output) else { return answer.write(nil, exitCode: 64) }
        // A failed stdout flush or redirection also arrives as input == -1.
        // No request body. Never wait for, consume or interpret stdin.
        let flags = fcntl(input, F_GETFL)
        guard input == STDIN_FILENO || input > STDERR_FILENO, flags >= 0, flags & O_ACCMODE != O_WRONLY,
              Self.matches(command, arguments: arguments, profile: AssistantProfile.selectedName)
        else { return answer.write(unavailable, exitCode: 64) }
        guard let generation = registration(), let first = try? observe(generation, ai: ai) else {
            return answer.write(unavailable)
        }
        return answer.write(first.payload) {
            // After the gate's pause, compare exact wire bytes. Swift String
            // equality alone would miss a canonically equivalent rename.
            guard Self.canAnswer(answer.output), let current = registration(), LinkText.same(current, generation),
                  let latest = try? observe(current), first.bytes == latest.bytes,
                  let final = registration(), LinkText.same(final, generation) else { return unavailable }
            return nil
        }
    }
}
