import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension DirectoryObservations.Owner {
    /// For the request's freshly prepared lifecycle, before apply(). Caller
    /// authentication remains entirely with the lifecycle coordinator. This
    /// assistant can be busy for a moment too.
    @MainActor func liveRename() async throws -> AssistantLifecycle.OwnerRename {
        try await AssistantChanges.pause {
            do { return try liveRenameNow() } catch { throw MachineDirectory.Failure.busy }
        }
    }

    @MainActor private func liveRenameNow() throws -> AssistantLifecycle.OwnerRename {
        let manager = try runningMain()
        let writer = try LiveRename.writer(manager)
        guard let image = LiveEnrollment.registeredImage, image == AppChatSocketServer.enrollmentImage,
              let member = MemberEntry.current, member.verifiesCurrentProcess() else { throw LiveRename.Denied() }
        let ticket = writer.renameAdmission.ticket()
        let key = try manager.phoneLink?.mainIdentity(for: manager)
        return liveRenameAdapter(member, ticket, key)
    }

    func liveRenameAdapter(_ member: MemberLease, _ ticket: LiveRename.Admission.Ticket,
                           _ key: LinkPublicKey?) -> AssistantLifecycle.OwnerRename {
        return LiveRename.adapter { request in
            try self.check()
            guard ticket.current, MemberEntry.current === member,
                  key == nil || key == request.operation.computer else { throw LiveRename.Denied() }
        }
    }
}

enum LiveRename {
    typealias Owners = PhoneEnrollmentOwners
    typealias Socket = PhoneEnrollmentSocket
    typealias File = PhonePrivateFile
    typealias Denied = File.Unknown
    typealias Receipt = AssistantLifecycle.Receipt
    typealias Document = AssistantRegistry.Document
    typealias Request = AssistantLifecycle.Rename
    static var paths: AssistantRegistry.Paths { .live }

    /// The actor can revoke a worker synchronously. Shut down the accepted
    /// socket before relinquishing the token. Only the server closes the fd,
    /// after detaching it here, so cancellation cannot hit a reused number.
    final class Admission: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var socket: Int32?

        struct Ticket: Sendable {
            let admission: Admission
            let generation: UInt64
            var current: Bool { admission.lock.withLock { admission.generation == generation } }
        }

        func ticket() -> Ticket { lock.withLock { Ticket(admission: self, generation: generation) } }
        func attach(_ fd: Int32?) { lock.withLock { socket = fd } }
        func invalidate() {
            lock.withLock {
                generation &+= 1
                if let socket { shutdown(socket, Int32(SHUT_RDWR)) }
            }
        }
    }

    /// `settingUp` also takes an assistant whose AI has not been chosen yet.
    @MainActor static func writer(_ manager: ConversationManager, settingUp: Bool = false) throws -> SettingsWriter {
        guard let writer = manager.settingsWriterStorage, writer.host === manager,
              SettingsClient.inProcessWriter === writer, writer.gate.admissionClosedReason == nil,
              manager.startupRecoveryDone, manager.isPolling,
              manager.runMode == .full || (settingUp && manager.runMode == .setup),
              !manager.isRestoringMind, !manager.admissionPaused, !manager.browserSettingsMutation,
              !manager.botSwitchCutoverInProgress, !manager.phoneExitPending, !manager.archiveExitPending,
              !manager.ordinaryUpgradeRunning, !manager.upgradeWorkerClosing, manager.upgradeParkedFor == nil,
              !manager.enrollmentPending, manager.mainIdentityRequest == nil,
              !HostQuit.shared.accepted, !HostExitPlan.closing, !Task.isCancelled,
              manager.admissionRefusal() == nil, SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite
        else { throw Denied() }
        return writer
    }

    /// The callback cannot escape OwnerRename. Its permit is armed for one
    /// synchronous publication only. Re-sample under registry.lock after
    /// staging, then pin both readers until the registry replacement returns.
    final class Permit {
        private(set) var deadline = Socket.now + 2
        func expireForTesting() {
            if adaCLIVersion.hasSuffix("-dev") { deadline = 0 }
        }
        private var check: ((Document) throws -> Void)?
        private var alive: (() throws -> Void)?
        private var locks: [ProfileFileLock] = []

        // After validate(), the publication callback can borrow both
        // settings readers until perform returns.
        func reader(_ url: URL) -> ProfileFileLock? {
            locks.first { $0.path == url.path }
        }

        fileprivate func perform(_ basis: Basis, _ socket: Socket, publish: () throws -> Void) throws {
            guard check == nil, alive == nil, Socket.now < deadline else { throw Denied() }
            defer {
                check = nil
                alive = nil
                for lock in locks { lock.release() }
                locks.removeAll()
            }
            alive = {
                try basis.pair.peer(basis.owners, socket.fd)
                guard !Task.isCancelled, socket.waiting() else { throw Denied() }
            }
            check = { [unowned self] original in
                let owners = basis.owners
                let replacement = owners.extra.data.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)
                for file in [replacement, owners.main.config.appendingPathComponent("secrets.lock"),
                             owners.extra.config.appendingPathComponent("secrets.lock")] {
                    locks.append(try File.lock(file))
                }
                guard try AssistantRegistry.encoded(original) == AssistantRegistry.encoded(basis.original),
                      try Basis(owners, basis.record, borrowing: locks.last).seal == basis.seal else { throw Denied() }
            }
            try connected()
            try publish()
            guard check == nil else { throw Denied() }
        }

        func validate(_ doc: Document) throws {
            guard let once = check else { throw Denied() }
            check = nil
            try once(doc)
        }

        func connected() throws {
            guard let alive else { throw Denied() }
            try alive()
        }
    }

    /// Only opaque identifiers and digests travel on this stream. No
    /// name, profile, key, caller, operation body or settings field.
    struct Exchange {
        let ref: String
        let basis: Basis
        func frame(_ stage: String) -> LinkJSON {
            .object([.init("v", .integer(1)), .init("stage", .string(stage)),
                     .init("ref", .string(ref)), .init("slot", .string(basis.record.slot)),
                     .init("seal", .string(basis.seal))])
        }
    }

    // Only the isolated selftest observes failures. Keep the phase local to
    // the exchange, including across the worker's synchronous mirror write.
    enum Phase: String {
        case preFinishWitness, sendFinish, receiveMirror, matchMirror, finalPeer, finalWitness
        case missingFinish, wrongFinish, mirror, metadata, resolve, verifyWitness
        case waitingToReply, sendMirror
        case finalConnection, waitForClose
    }

    /// Nonisolated, on the lifecycle worker in the original task. No
    /// suspension, detached publication, reconnect or second callback.
    fileprivate static func adapter(check: @escaping @Sendable (Request) throws -> Void) -> AssistantLifecycle.OwnerRename {
        { request, publish in
            var begun = false
            do {
                request.trail.at("live rename: own state")
                try check(request)
                try exchange(request, current: {
                    Socket.now < request.permit.deadline && (try? check(request)) != nil && !Task.isCancelled
                }, publish: {
                    begun = true
                    try publish()
                })
            } catch let refusal as AssistantLifecycle.Refusal {
                throw refusal
            } catch is AssistantLifecycle.Interrupted {
                throw AssistantLifecycle.Interrupted()
            } catch {
                // A worker that is busy only closes the connection. Before
                // the publication that is no answer yet.
                throw AssistantLifecycle.Refusal(begun ? .unavailable : .busy)
            }
        }
    }

    private static func exchange(_ request: Request, current: @escaping @Sendable () -> Bool,
                                 publish: () throws -> Void) throws {
        func at(_ step: String) { request.trail.at("live rename: " + step) }
        let owners = try Owners.live(profile: request.member.id, generation: request.member.generation, main: true)
        let basis = try Basis(owners, request.receipt, at: at)
        at("request")
        try basis.match(request)
        at("connection")
        let socket = try Socket.connectOwner(endpoint(owners).path,
                                             deadline: request.permit.deadline, current: current)
        defer { close(socket.fd) }
        try basis.pair.peer(owners, socket.fd)
        let exchange = Exchange(ref: UUID().uuidString, basis: basis)
        at("answer of the other assistant")
        try socket.sendFrame(exchange.frame("reserve"))
        guard try socket.receive() == exchange.frame("reserved") else { throw Denied() }
        at("reservation")
        try request.permit.perform(basis, socket, publish: publish)
        // The callback has returned. Even an apparent success from the
        // peer is insufficient without our own independent witness.
        at("confirmation")
        var phase = Phase.preFinishWitness
        do {
            _ = try basis.committed()
            phase = .sendFinish
            try socket.sendFrame(exchange.frame("finish"))
            phase = .receiveMirror
            let reply = try socket.receive()
            phase = .matchMirror
            guard reply == exchange.frame("mirrored") else { throw Denied() }
            phase = .finalPeer
            try basis.pair.peer(owners, socket.fd)
            phase = .finalConnection
            try verifyWhileConnected(socket) {
                phase = .finalWitness
                let name = try basis.committed()
                try basis.verifyMirror(name, phase: &phase)
                phase = .finalConnection
            }
        } catch {
            if adaCLIVersion.hasSuffix("-dev") {
                RenameFailureProbe.shared.record(phase, socket)
            }
            // Leave an uncertain handoff pending for witness-based recovery.
            throw AssistantLifecycle.Interrupted()
        }
    }

    // Linux can still report the peer PID after disconnect. Check the
    // quiet stream and the original admission on both sides of the disk reads.
    static func verifyWhileConnected(_ socket: Socket, _ verify: () throws -> Void) throws {
        guard socket.waiting(), !Task.isCancelled else { throw Denied() }
        try verify()
        guard socket.waiting(), !Task.isCancelled, Socket.now < socket.deadline else { throw Denied() }
    }

    // The client closes in exchange's defer, including on failure. EOF
    // only ends the writer reservation. There is no further request or ack.
    static func waitForClientClose(_ socket: Socket) throws {
        while socket.current() {
            // Use the socket's usual poll interval, capped at the remaining
            // whole milliseconds. Only a quiet interval continues the wait.
            let remaining = (socket.deadline - Socket.now) * 1000
            guard remaining >= 1 else { break }
            var item = pollfd(fd: socket.fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, Int32(min(remaining, 50)))
            if ready == 0 { continue }
            var byte: UInt8 = 0
            guard ready > 0, item.revents & Int16(POLLIN | POLLHUP) != 0,
                  item.revents & Int16(POLLERR | POLLNVAL) == 0,
                  socket.current(), Socket.now < socket.deadline,
                  recv(socket.fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT)) == 0
            else { break }
            return
        }
        // Fence a failed wait here, before the actor detaches the descriptor.
        shutdown(socket.fd, Int32(SHUT_RDWR))
        throw Denied()
    }

    private static func receive(_ fd: Int32, _ token: AppChatSocketServer.AcceptToken, _ ticket: Admission.Ticket,
                                _ trail: AssistantLifecycle.Trail) throws -> (Socket, Exchange) {
        guard let generation = MemberEntry.generation else { throw Denied() }
        let owners = try Owners.live(profile: AssistantProfile.selectedName, generation: generation, main: false)
        // Reject unrelated clients before even looking up a journal slot.
        trail.at("first assistant")
        var evidence: [String] = []
        let pid = try owners.owner(owners.main, id: AssistantProfile.defaultName, local: false, evidence: &evidence)
        guard Owners.peer(fd) == pid else { throw Denied() }
        let socket = Socket(fd: fd, deadline: Socket.now + 3, current: { !token.stopped && ticket.current })
        trail.at("request")
        let input = try socket.receive()
        guard let ref = input.member("ref")?.stringValue, UUID(uuidString: ref)?.uuidString == ref,
              let slot = input.member("slot")?.stringValue else { throw Denied() }
        let basis = try Basis(owners, pending(slot), at: trail.at)
        trail.at("comparison")
        try basis.pair.peer(owners, fd)
        let exchange = Exchange(ref: ref, basis: basis)
        guard input == exchange.frame("reserve"), socket.waiting() else { throw Denied() }
        return (socket, exchange)
    }

    @MainActor static func serve(_ fd: Int32, token: AppChatSocketServer.AcceptToken,
                                 manager: ConversationManager, writer owner: SettingsWriter) async {
        let trail = AssistantLifecycle.Trail()
        do {
            let admission = owner.renameAdmission
            let ticket = admission.ticket()
            let (socket, exchange) = try await Socket.io { try receive(fd, token, ticket, trail) }
            let basis = exchange.basis
            trail.at("own state")
            await manager.dropPhoneLinkWithoutKey()
            guard try writer(manager, settingUp: true) === owner, socket.waiting(), ticket.current,
                  manager.appFolder.path == basis.owners.extra.data.path,
                  manager.phoneLink == nil || (basis.record.knownKey != nil &&
                      manager.phoneLink?.assistantPublicKeyHex == basis.record.knownKey),
                  let held = owner.gate.acquireIfIdle() else { throw Denied() }
            admission.attach(fd)
            defer {
                admission.attach(nil)
                owner.gate.release(held)
                owner.afterRelease()
            }
            trail.at("reservation")
            try await withTaskCancellationHandler {
                try await Socket.io {
                    guard try Basis(basis.owners, basis.record).seal == basis.seal,
                          socket.waiting() else { throw Denied() }
                    try basis.pair.peer(basis.owners, fd)
                    try socket.sendFrame(exchange.frame("reserved"))
                    let finish = try? socket.receive()
                    let confirmed = finish == exchange.frame("finish")
                    // Fence publication before releasing the token, even
                    // on a short frame or timeout. A lost reply can only
                    // reconcile an already committed, matching decision.
                    if !confirmed {
                        shutdown(fd, Int32(SHUT_RDWR))
                        // The last peer check and rename share registry.lock.
                        // Allow an already admitted critical section to drain
                        // before releasing the token. Never wait with a disk
                        // lock held or extend this grace for another request.
                        let end = Socket.now + 0.25
                        while Socket.now < end {
                            if let reader = try? File.lock(paths.lock) {
                                reader.release()
                                break
                            }
                            usleep(1_000)
                        }
                    }
                    var phase = Phase.mirror
                    do {
                        try basis.mirror(current: socket.current, phase: &phase)
                        phase = .waitingToReply
                        guard confirmed, socket.waiting() else { throw Denied() }
                        phase = .sendMirror
                        try socket.sendFrame(exchange.frame("mirrored"))
                        // mirror() has released all its file locks. Keep the
                        // accepted fd attached to admission until client close.
                        phase = .waitForClose
                        try waitForClientClose(socket)
                    } catch {
                        if adaCLIVersion.hasSuffix("-dev") {
                            let failed = confirmed ? phase : (finish == nil ? .missingFinish : .wrongFinish)
                            RenameFailureProbe.shared.record(failed, socket, extra: true)
                        }
                        throw error
                    }
                }
            } onCancel: { admission.invalidate() }
            refused = ""
        } catch {
            // Closing the descriptor is the only negative response.
            shutdown(fd, Int32(SHUT_RDWR))
            // The first assistant asks again for a while: one line is enough.
            if refused != trail.step { print("[assistants] new name not taken, step \(trail.step)") }
            refused = trail.step
        }
    }

    @MainActor private static var refused = ""
}
