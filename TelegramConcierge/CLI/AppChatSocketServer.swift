import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
import OpenCombineDispatch
#endif
#if canImport(Glibc)
import Glibc
#endif

/// JSON-lines chat server on a Unix domain socket — the wire behind the
/// Ubuntu Touch companion app's chat window.
///
/// Like TerminalSession, this is a FRONT-END over ConversationManager, not a
/// transport: input enters via `sendFromApp` (origin channel `.app`), and
/// output is the observed published conversation history. The private
/// enrollment branch leaves chat before parsing its first frame and uses
/// only the authenticated owner's descriptor. Neither protocol introduces
/// a tool schema or model-visible authorization surface.
/// Several clients may connect at once (each gets a history snapshot plus
/// live events), and the terminal REPL can be open at the same time.
///
/// Security: the socket is chmod 0600 inside the user's data root, and every
/// accepted connection must present our own UID (SO_PEERCRED on Linux,
/// getpeereid on macOS) before a single byte is parsed. A process that
/// passes that check already holds every privilege `briglia` itself has — the
/// socket grants nothing new.
///
/// Privacy mode (`/hide`) applies to this window exactly like the terminal:
/// message events are withheld while enabled and replayed in order on
/// `/show`; tool names in activity updates degrade to a generic "working…".
@MainActor
final class AppChatSocketServer {
    static let shared = AppChatSocketServer()
    nonisolated static let enrollmentImage = FirstAddAdmission.executableIdentity
    private var enrollmentFixture: PhoneEnrollmentHost?
    private var boundPath: String?
    private var renameSocket: HostDir.FileIdentity?
    /// Where a running extra is told its new name (never the first one).
    private var renames: AppChatSocketServer?
    private var renameTask: Task<Void, Never>?

    /// Opens as soon as this extra has its member, instance and settings
    /// writer, which may be a moment after its start.
    private func openRenames(_ manager: ConversationManager) {
        guard AssistantProfile.isExtra, renameTask == nil else { return }
        renameTask = Task { [weak self, weak manager] in
            while !Task.isCancelled {
                guard let current = manager else { return }
                if let server = try? await Self.liveRenameListener(for: current) {
                    guard let self, !Task.isCancelled else { return server.stop() }
                    self.renames = server
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// Retained until stop(), which comes before this process gives back its
    /// member, instance or writer. A distinct endpoint keeps even the
    /// unsolicited chat hello off this connection.
    private static func liveRenameListener(for manager: ConversationManager) async throws -> AppChatSocketServer {
        let writer = try LiveRename.writer(manager, settingUp: true)
        let ticket = writer.renameAdmission.ticket()
        let folder = manager.appFolder
        let (fd, url, identity) = try await PhoneEnrollmentSocket.io { try bindRename(in: folder) }
        guard ticket.current, (try? LiveRename.writer(manager, settingUp: true)) === writer else {
            close(fd)
            if (try? LiveRename.socketIdentity(url)) == identity { unlink(url.path) }
            throw LiveRename.Denied()
        }
        let server = AppChatSocketServer()
        server.manager = manager
        server.boundPath = url.path
        server.renameSocket = identity
        server.listenerFD = fd
        let token = AcceptToken()
        server.acceptToken = token
        server.startAcceptLoop(listenerFD: fd, token: token, renameWriter: writer)
        return server
    }

    nonisolated private static func bindRename(in folder: URL) throws -> (Int32, URL, HostDir.FileIdentity) {
        guard AssistantProfile.isExtra, let member = MemberEntry.current,
              member.verifiesCurrentProcess(), member.sidecar.role == "assistant",
              let generation = MemberEntry.generation, InstanceLease.verifiedLocalOwner,
              let image = enrollmentImage, image == FirstAddAdmission.executableIdentity,
              let owners = try? PhoneEnrollmentOwners.live(profile: AssistantProfile.selectedName,
                                                           generation: generation, main: false),
              folder.path == owners.extra.data.path,
              case .admitted(let replacement) = MemoryReplacementLock.shared(waitSeconds: 0)
        else { throw LiveRename.Denied() }
        defer { replacement.release() }
        _ = try owners.directory(owners.extra.data)
        let url = LiveRename.endpoint(owners)
        unlink(url.path)  // from a crashed predecessor: this process holds the instance
        guard let fd = makeListener(path: url.path, privateOwner: true) else { throw LiveRename.Denied() }
        let identity: HostDir.FileIdentity
        do { identity = try LiveRename.socketIdentity(url) }
        catch { close(fd); throw LiveRename.Denied() }
        return (fd, url, identity)
    }

    nonisolated static let protocolVersion = 1
    /// History snapshot size on connect — fills any phone screen many times
    /// over without shipping a whole long-lived conversation.
    nonisolated static let historySnapshotLimit = 200
    /// Inbound line cap. Requests carry text and file PATHS, never bytes, so
    /// a line beyond this is a broken or hostile client.
    nonisolated static let maxInboundLineBytes = 1_048_576
    /// Per-file cap for `send` attachments — copies are streamed, but the
    /// media folder lives on a phone's disk; refuse anything that would hurt.
    nonisolated static let maxAttachmentBytes = 100 * 1024 * 1024
    /// Voice notes are minutes of Opus/WAV, not gigabytes.
    nonisolated static let maxVoiceBytes = 50 * 1024 * 1024

    nonisolated static var socketURL: URL {
        StoragePaths.dataRoot.appendingPathComponent("app-chat.sock")
    }

    private weak var manager: ConversationManager?
    private var cancellables = Set<AnyCancellable>()
    private var listenerFD: Int32 = -1
    private var clients: [ClientHandle] = []
    private var nextClientId = 0
    private var historyToken = AcceptToken()
    private var historyBlocked = false
    private var firstBeforeReplacement: Int?
    private var submitArchive = AppChatArchiveLookup()
    private var submissions = [UUID: Task<AppChatSubmit.Result, Never>]()
    private var admittingSubmission = false
    private var legacySends = 0
    private var transcriptions = [UUID: Task<AppChatTranscribe.Result, Never>]()
    private var waitingForReplacement = [CheckedContinuation<Void, Never>]()
    nonisolated(unsafe) static var submitCheckpointForTesting: ((String) -> Void)?

    @MainActor
    private final class Command {
        let client: ClientHandle
        var resetAfterReply = false
        init(_ client: ClientHandle) { self.client = client }
    }
    @TaskLocal private static var command: Command?

    /// Message ids already broadcast as final history entries.
    private var broadcastFinalIds = Set<UUID>()
    private var broadcastSentCounts = [UUID: Int]()
    /// Message ids broadcast in their queued (mid-turn pending) form.
    private var broadcastQueuedIds = Set<UUID>()
    /// Message events withheld while privacy mode is active, replayed in
    /// order on /show — TerminalSession's hiddenWhilePrivate contract.
    private var heldWhilePrivate: [[String: Any]] = []

    #if canImport(Combine)
    private var mainScheduler: DispatchQueue { DispatchQueue.main }
    #else
    private var mainScheduler: DispatchQueue.OCombine { DispatchQueue.main.ocombine }
    #endif

    // MARK: - Lifecycle

    /// Bind, subscribe, and start accepting. Failure to bind is loud but
    /// non-fatal: the agent keeps running on its other channels.
    func start(manager: ConversationManager) {
        guard listenerFD < 0 else { return }
        self.manager = manager
        openRenames(manager)
        // Seed dedup with existing history so startup doesn't re-broadcast
        // the whole conversation (clients receive it via their snapshot).
        seedBroadcastIds(manager)

        let path = Self.socketURL.path
        guard let fd = Self.makeListener(path: path) else { return }
        boundPath = path
        listenerFD = fd
        historyBlocked = manager.replacingChatHistory || (try? ChatEpochs.read().unsettled) != false
        if historyBlocked && !manager.replacingChatHistory { print("[Chat] " + ChatEpochs.saveWarning) }
        subscribe(to: manager)
        // (The listener is non-blocking and close-on-exec, or there is
        // none: `makeListener`.)
        if RuntimeSeams.isDev, let raw = ProcessInfo.processInfo.environment[Self.acceptGapKey], let ms = UInt32(raw), ms > 0, ms <= 5_000 {
            Self.acceptGapMicrosecondsForTesting = ms * 1_000
        }
        let token = AcceptToken()
        acceptToken = token
        startAcceptLoop(listenerFD: fd, token: token)
    }

    func startForEnrollmentTesting(_ fixture: PhoneEnrollmentHost, path: String) throws {
        guard listenerFD < 0, let fd = Self.makeListener(path: path) else { throw PhonePrivateFile.Unknown() }
        boundPath = path
        enrollmentFixture = fixture
        listenerFD = fd
        let token = AcceptToken()
        acceptToken = token
        startAcceptLoop(listenerFD: fd, token: token)
    }

    /// Says to an accept loop that its listener is closed (the descriptor's
    /// number can be given to something else right after).
    final class AcceptToken: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var stopped: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func stop() { lock.lock(); value = true; lock.unlock() }

        // Revocation and each nonblocking write are ordered. Never wait
        // for space in the peer's socket with this lock held.
        func writeHistory(_ fd: Int32, _ address: UnsafeRawPointer, _ count: Int) -> Int? {
            lock.lock()
            defer { lock.unlock() }
            guard !value else { return nil }
            return write(fd, address, count)
        }
    }
    private var acceptToken: AcceptToken?

    /// Development builds only: milliseconds between `accept` and the
    /// close-on-exec flag (the test of a connection that arrives while an
    /// in-place restart reaches its exec).
    nonisolated static let acceptGapKey = "BRIGLIA_TEST_ACCEPT_GAP_MS"
    nonisolated(unsafe) static var acceptGapMicrosecondsForTesting: UInt32?
    /// Selftests only: the close-on-exec flag cannot be set.
    nonisolated(unsafe) static var failCloexecForTesting = false
    /// Selftests only: the listener's flags cannot be set.
    nonisolated(unsafe) static var failListenerFlagsForTesting = false

    /// Close the listener and every client. Used by shutdown and tests; a
    /// crashed process instead relies on the next start()'s stale unlink.
    func stop() {
        renameTask?.cancel()
        renameTask = nil
        renames?.stop()
        renames = nil
        if listenerFD >= 0 {
            acceptToken?.stop()
            acceptToken = nil
            shutdown(listenerFD, Int32(SHUT_RDWR))
            close(listenerFD)
            listenerFD = -1
        }
        if let boundPath {
            if let renameSocket {
                manager?.settingsWriterStorage?.renameAdmission.invalidate()
                if (try? LiveRename.socketIdentity(URL(fileURLWithPath: boundPath))) == renameSocket {
                    unlink(boundPath)
                }
                self.renameSocket = nil
            } else { unlink(boundPath) }
        }
        boundPath = nil
        enrollmentFixture = nil
        invalidateHistory()
        for client in clients { client.shutdownConnection() }
        clients.removeAll()
        cancellables.removeAll()
        resumeTranscriptions()
        broadcastFinalIds.removeAll()
        broadcastSentCounts.removeAll()
        broadcastQueuedIds.removeAll()
        heldWhilePrivate.removeAll()
    }

    nonisolated static func makeListener(path: String, privateOwner: Bool = false) -> Int32? {
        // sockaddr_un caps the path (104/108 bytes). The production path
        // (~/.local/share/briglia/app-chat.sock) is far below it; exotic
        // $XDG_DATA_HOME overrides get a readable refusal, not a crash.
        var addr = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = path.utf8CString
        guard pathBytes.count <= capacity else {
            if privateOwner { return nil }
            print("[AppChatSocket] ✖ socket path too long for sockaddr_un (\(path)) — app chat disabled")
            return nil
        }
        if !privateOwner { unlink(path) }  // stale chat socket from a crashed predecessor

        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else {
            print("[AppChatSocket] ✖ socket() failed (errno \(errno)) — app chat disabled")
            return nil
        }
        // Two flags, both checked before the socket gets its name. Not
        // across the in-place restart: the new image binds its own. And
        // non-blocking: a connection is taken with a lock held
        // (`ExecDescriptors`) that the restart needs, so the listener must
        // never block inside `accept`. Without either there is no app
        // socket rather than one that can hold a restart or outlive it.
        let flags = fcntl(fd, F_GETFL)
        guard !failListenerFlagsForTesting, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            print("[AppChatSocket] ✖ the socket's flags could not be set (errno \(errno)) — app chat disabled")
            close(fd)
            return nil
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            pathBytes.withUnsafeBytes { src in
                dst.copyBytes(from: src.prefix(capacity))
            }
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            if !privateOwner { print("[AppChatSocket] ✖ bind(\(path)) failed (errno \(errno)) — app chat disabled") }
            close(fd)
            return nil
        }
        // 0600 immediately after bind. Defense in depth only — the peer-UID
        // check on every accept is the real gate.
        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else {
            print("[AppChatSocket] ✖ listen() failed (errno \(errno)) — app chat disabled")
            close(fd)
            unlink(path)
            return nil
        }
        return fd
    }

    private nonisolated func startAcceptLoop(listenerFD: Int32, token: AcceptToken, renameWriter: SettingsWriter? = nil) {
        Thread.detachNewThread { [weak self] in
            // Pin the running installation before accepting the first
            // connection, on the listener's existing worker thread.
            _ = AppChatSocketServer.enrollmentImage
            while true {
                // Wait for a connection without the lock; take it with it.
                var waiting = pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&waiting, 1, 250)
                if token.stopped { break }  // listener closed (stop())
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 { continue }
                // A connection ends with the image that accepted it: across
                // the in-place restart its peer sees the end of the stream,
                // never silence from an image that no longer reads it. The
                // descriptor gets its close-on-exec flag in the same locked
                // step that creates it, and the exec path holds that lock
                // from before its exec: no accepted descriptor exists
                // without the flag when the image is replaced. One whose
                // flag cannot be set is closed.
                let taken: (fd: Int32, fatal: Bool) = ExecDescriptors.accepting {
                    if token.stopped { return (-1, true) }
                    let fd = accept(listenerFD, nil, nil)
                    if fd < 0 {
                        let code = errno
                        return (-1, !(code == EINTR || code == EAGAIN || code == EWOULDBLOCK || code == ECONNABORTED))
                    }
                    if let gap = Self.acceptGapMicrosecondsForTesting { usleep(gap) }
                    if Self.failCloexecForTesting || fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 {
                        close(fd)
                        return (-1, false)
                    }
                    return (fd, false)
                }
                if taken.fatal { break }  // listener closed (stop()) or fatal
                let fd = taken.fd
                guard fd >= 0 else { continue }
                // (A connection taken from a non-blocking listener inherits
                // that mode on some systems; the connection itself blocks.)
                let mode = fcntl(fd, F_GETFL)
                if mode >= 0, mode & O_NONBLOCK != 0 { _ = fcntl(fd, F_SETFL, mode & ~O_NONBLOCK) }
                guard let peer = Self.peerUID(of: fd), peer == getuid() else {
                    print("[AppChatSocket] refused connection: peer UID mismatch")
                    close(fd)
                    continue
                }
                // A client that stops reading must not pin a write thread or
                // grow its event queue forever: a stalled send times out,
                // marks the client failed, and cleanup closes it.
                var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO,
                               &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
                #if !canImport(Glibc)
                // Belt and braces on Darwin: suppress SIGPIPE at the socket
                // level too, so a write racing a client hangup is a plain
                // EPIPE even in entry points that skipped prepareIO()'s
                // process-wide ignore. (Linux has no SO_NOSIGPIPE; the
                // daemon's SIG_IGN covers it there.)
                var noSigpipe: Int32 = 1
                let suppressed = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE,
                                            &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
                if renameWriter != nil && suppressed != 0 { close(fd); continue }
                #endif
                Task { @MainActor [weak self] in
                    guard let self, self.acceptToken === token, !token.stopped else { close(fd); return }
                    if let renameWriter {
                        defer { close(fd) }
                        guard let manager = self.manager else { return }
                        await LiveRename.serve(fd, token: token, manager: manager, writer: renameWriter)
                    } else {
                        self.addClient(fd: fd, token: token)
                    }
                }
            }
        }
    }

    #if canImport(Glibc)
    /// Swift's Glibc module does not export `struct ucred` (its _GNU_SOURCE
    /// gating defeats the importer), so mirror its fixed kernel layout —
    /// pid/uid/gid, three 32-bit fields on every Linux ABI — and read
    /// SO_PEERCRED into it manually. SO_PEERCRED itself is also unexported;
    /// it is 17 in asm-generic (x86-64, arm64, riscv — every target Briglia
    /// ships for; only historic sparc/parisc differ).
    private struct LinuxPeerCred {
        var pid: Int32 = 0
        var uid: UInt32 = 0
        var gid: UInt32 = 0
    }
    nonisolated private static let soPeerCred: Int32 = 17
    #endif

    /// UID of the process on the other end of a connected Unix socket.
    nonisolated static func peerUID(of fd: Int32) -> uid_t? {
        #if canImport(Glibc)
        var cred = LinuxPeerCred()
        var len = socklen_t(MemoryLayout<LinuxPeerCred>.size)
        guard getsockopt(fd, SOL_SOCKET, soPeerCred, &cred, &len) == 0,
              len == socklen_t(MemoryLayout<LinuxPeerCred>.size) else { return nil }
        return uid_t(cred.uid)
        #else
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
        #endif
    }

    // MARK: - Client management

    nonisolated static func setBlocking(_ blocking: Bool, _ fd: Int32) -> Bool {
        let mode = fcntl(fd, F_GETFL)
        return mode >= 0 && fcntl(fd, F_SETFL, blocking ? mode & ~O_NONBLOCK : mode | O_NONBLOCK) == 0
    }

    private func addClient(fd: Int32, token: AcceptToken) {
        // macOS ignores MSG_DONTWAIT when sending. Only the descriptor's own
        // mode keeps a write from waiting, and a write that waits with the
        // history token locked would hold up every other client and the
        // assistant itself.
        guard Self.setBlocking(false, fd) else { close(fd); return }
        let handle = ClientHandle(id: nextClientId, fd: fd)
        nextClientId += 1
        clients.append(handle)
        sendHello(to: handle)

        // Reader thread yields whole lines into an ordered stream; a single
        // MainActor task consumes them so requests are handled in arrival
        // order (independent Tasks per line would not guarantee that).
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let maxBytes = Self.maxInboundLineBytes
        Thread.detachNewThread {
            var buffer = Data()
            var first = true
            var overflowed = false
            reading: while true {
                var chunk = [UInt8](repeating: 0, count: 65536)
                let n = read(fd, &chunk, 65536)
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                        if poll(&item, 1, -1) >= 0 || errno == EINTR { continue }
                    }
                    break
                }
                // A record separator as the very first byte switches this
                // connection permanently out of the chat protocol. No
                // private input ever reaches the general command parser.
                if first && chunk[0] == PhoneEnrollmentSocket.start {
                    if n == 1 { continuation.yield("") }
                    break reading
                }
                first = false
                buffer.append(contentsOf: chunk[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    guard lineData.count <= maxBytes else {
                        overflowed = true
                        break reading
                    }
                    if let line = String(data: lineData, encoding: .utf8),
                       !line.trimmingCharacters(in: .whitespaces).isEmpty {
                        continuation.yield(line)
                    }
                }
                if buffer.count > maxBytes {
                    overflowed = true
                    break reading
                }
            }
            #if os(macOS)
            // The request loop can still be awaiting a mutation when the
            // reader sees EOF. Revoke that connection before draining it.
            handle.readEnded.stop()
            #endif
            if overflowed {
                handle.send(["type": "error",
                             "message": "request line exceeds \(maxBytes) bytes — closing connection"])
            }
            continuation.finish()
        }
        Task { @MainActor [weak self] in
            for await line in stream {
                // A reset retires the audience immediately. Keep draining
                // until the reader ends, so only it gives up the descriptor.
                guard self?.clients.contains(where: { $0 === handle }) == true else { continue }
                if line.isEmpty {
                    guard let self, !token.stopped else { break }
                    self.clients.removeAll { $0 === handle }
                    let fixture = self.enrollmentFixture
                    let manager = self.manager
                    // That exchange expects a connection that waits.
                    guard await handle.flushedForEnrollment(), !token.stopped, Self.setBlocking(true, fd) else { break }
                    await PhoneEnrollmentSocket.serve(fd, token: token, manager: manager, fixture: fixture)
                    break
                }
                await self?.handle(line: line, from: handle)
            }
            if let self { self.removeClient(handle) } else { handle.closeConnection() }
        }
    }

    private func removeClient(_ handle: ClientHandle) {
        clients.removeAll { $0 === handle }
        handle.historyTask?.cancel()
        handle.closeConnection()
    }

    private func broadcast(_ event: [String: Any]) {
        for client in clients { client.send(event) }
    }

    // MARK: - Outbound events

    private func subscribe(to manager: ConversationManager) {
        // These publications are synchronous on the manager's main actor.
        // An old list queued for later could cross a replacement boundary.
        manager.$replacingChatHistory
            .dropFirst()
            .sink { [weak self] replacing in self?.replacementChanged(replacing) }
            .store(in: &cancellables)

        manager.$messages
            .sink { [weak self] messages in self?.broadcastNewMessages(messages) }
            .store(in: &cancellables)

        manager.$pendingMidTurnMessages
            .sink { [weak self] pending in self?.broadcastQueuedMessages(pending) }
            .store(in: &cancellables)

        manager.$isTurnActive
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] _ in self?.broadcastStatus() }
            .store(in: &cancellables)

        manager.$turnActivity
            .receive(on: mainScheduler)
            .sink { [weak self] _ in self?.broadcastStatus() }
            .store(in: &cancellables)

        manager.$statusMessage
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] _ in self?.broadcastStatus() }
            .store(in: &cancellables)

        manager.$isPrivacyModeEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                if enabled { self?.invalidateHistory() }
            }
            .store(in: &cancellables)

        manager.$isPrivacyModeEnabled
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] enabled in self?.privacyModeChanged(enabled) }
            .store(in: &cancellables)

        manager.$error
            .compactMap { $0 }
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] message in
                self?.broadcast(["type": "error", "message": message])
            }
            .store(in: &cancellables)

        manager.$maintenanceNotice
            .compactMap { $0 }
            .removeDuplicates()
            .receive(on: mainScheduler)
            .sink { [weak self] message in
                self?.broadcast(["type": "notice", "message": message])
            }
            .store(in: &cancellables)

        // /stop visibility (§4.2): every local stop notice, repeats included
        // (deliberately no removeDuplicates); the UT app shows `notice`.
        manager.stopNoticeEvents
            .receive(on: mainScheduler)
            .sink { [weak self] message in
                self?.broadcast(["type": "notice", "message": message])
            }
            .store(in: &cancellables)

        // A stopped request starting/finishing changes the composed activity.
        manager.$stoppedRunsFinishing
            .receive(on: mainScheduler)
            .sink { [weak self] _ in self?.broadcastStatus() }
            .store(in: &cancellables)
    }

    private func seedBroadcastIds(_ manager: ConversationManager) {
        broadcastSentCounts.removeAll()
        for row in manager.messages {
            if let files = row.sentFiles { broadcastSentCounts[row.id] = files.count }
        }
        broadcastQueuedIds = Set(manager.pendingMidTurnMessages.map(\.id))
        broadcastFinalIds = Set(manager.messages.compactMap {
            $0.submission != nil && broadcastQueuedIds.contains($0.id) ? nil : $0.id
        })
    }

    /// `send` and `voice` promise their ack before the message itself. The ack
    /// follows the append without a suspension, so one turn of the main actor
    /// is enough. The lists are read again: a failed save takes its row back.
    private func afterLegacyAck() -> Bool {
        guard legacySends > 0 else { return false }
        Task { @MainActor [weak self] in
            guard let self, let manager = self.manager else { return }
            let open = self.legacySends
            self.legacySends = 0
            defer { self.legacySends = open }
            self.broadcastNewMessages(manager.messages)
            self.broadcastQueuedMessages(manager.pendingMidTurnMessages)
        }
        return true
    }

    private func sendLegacy(_ text: String, attachments: [URL] = [], to manager: ConversationManager) async -> ConversationManager.AppSubmitOutcome {
        legacySends += 1
        defer { legacySends -= 1 }
        return await manager.sendFromApp(text: text, attachments: attachments)
    }

    private func broadcastNewMessages(_ messages: [Message]) {
        guard !historyBlocked, !admittingSubmission, !afterLegacyAck() else { return }
        for message in messages {
            // Files can finish after the text is already visible. The same
            // message id updates the existing bubble on connected clients.
            guard let notify = message.notifyApp else { continue }
            let count = message.sentFiles?.count ?? 0
            if broadcastFinalIds.contains(message.id), count <= (broadcastSentCounts[message.id] ?? 0) { continue }
            if count > 0 { broadcastSentCounts[message.id] = count }
            if message.submission != nil && broadcastQueuedIds.contains(message.id) { continue }
            broadcastFinalIds.insert(message.id)
            guard var event = Self.renderMessageEvent(message, queued: false) else { continue }
            if message.role == .assistant && notify { event["for"] = "app" }
            deliverMessageEvent(event)
        }
    }

    private func broadcastQueuedMessages(_ pending: [Message]) {
        guard !historyBlocked, !admittingSubmission else { return }
        // The queue publishes its removal before a synchronous transfer
        // can fail and put the batch back. Check its result after the save.
        let taken = (manager?.pendingMidTurnMessages ?? []).filter { message in
            message.submission != nil && !pending.contains { $0.id == message.id }
        }
        if !taken.isEmpty {
            Task { @MainActor [weak self, historyToken] in
                guard let self, self.historyToken === historyToken, let manager = self.manager else { return }
                for message in taken where manager.lastSavedMessageIDs.contains(message.id) &&
                    !manager.pendingMidTurnMessages.contains(where: { $0.id == message.id }) {
                    self.broadcastQueuedIds.remove(message.id)
                    self.broadcastNewMessages([message])
                }
            }
        }
        guard !afterLegacyAck() else { return }
        for message in pending
        where !broadcastQueuedIds.contains(message.id) && !broadcastFinalIds.contains(message.id) {
            broadcastQueuedIds.insert(message.id)
            guard let event = Self.renderMessageEvent(message, queued: true) else { continue }
            deliverMessageEvent(event)
        }
    }

    private func deliverMessageEvent(_ event: [String: Any]) {
        if manager?.isPrivacyModeEnabled == true {
            heldWhilePrivate.append(event)
        } else {
            for client in clients { client.sendHistory(event, token: historyToken) }
        }
    }

    private func invalidateHistory() {
        historyToken.stop()
        historyToken = AcceptToken()
        for client in clients { client.historyTask?.cancel() }
    }

    private func replacementChanged(_ replacing: Bool) {
        invalidateHistory()
        let epochs = try? ChatEpochs.read()
        historyBlocked = replacing || epochs?.unsettled != false
        if replacing {
            submitArchive = AppChatArchiveLookup()
            firstBeforeReplacement = epochs?.first
            return
        }
        guard let manager else { return }
        // On a proven abort old clients that reconnect while still
        // private are owed the same replay when privacy ends.
        if historyBlocked || epochs?.first != firstBeforeReplacement || !manager.isPrivacyModeEnabled {
            heldWhilePrivate.removeAll()
        }
        resumeTranscriptions()
        firstBeforeReplacement = nil
        seedBroadcastIds(manager)
        for client in clients {
            if let command = Self.command, command.client === client {
                command.resetAfterReply = true
            } else {
                client.resetHistory()
            }
        }
        clients.removeAll()
    }

    private func privacyModeChanged(_ enabled: Bool) {
        if !historyBlocked, !enabled, manager?.isPrivacyModeEnabled == false, !heldWhilePrivate.isEmpty {
            for event in heldWhilePrivate { deliverMessageEvent(event) }
            heldWhilePrivate.removeAll()
        }
        broadcastStatus()
    }

    private func broadcastStatus() {
        broadcast(currentStatusEvent())
    }

    private func currentStatusEvent() -> [String: Any] {
        var event: [String: Any] = ["type": "status"]
        guard let manager else { return event }
        event["turn_active"] = manager.isTurnActive
        event["turn_started"] = manager.activeTurnStarted?.timeIntervalSince1970
        event["privacy"] = manager.isPrivacyModeEnabled
        event["status"] = manager.statusMessage
        event["activity"] = Self.composedActivity(
            current: manager.turnActivity.map { Self.activityDescription($0, privacy: manager.isPrivacyModeEnabled) },
            stopped: manager.stoppedRunActivitySuffix(privacy: manager.isPrivacyModeEnabled))
        return event
    }

    /// /stop visibility (§4.3): the current activity plus, separately, a
    /// stopped request that is still finishing — both, whether or not a
    /// newer turn runs. No new JSON key. nil (key omitted) when neither.
    nonisolated static func composedActivity(current: String?, stopped: String?) -> String? {
        switch (current, stopped) {
        case let (current?, stopped?): return "\(current) · \(stopped)"
        case let (current?, nil): return current
        case let (nil, stopped?): return stopped
        case (nil, nil): return nil
        }
    }

    /// Fast, readable refusal for an attachment path before it is handed to
    /// the manager: must exist, be a REGULAR file (stat follows symlinks, so
    /// a link to a real file passes; FIFOs, devices and sockets are refused —
    /// /dev/zero reports size 0 and would otherwise pass a size gate straight
    /// into an unbounded read), and fit the size cap. This is UX, not the
    /// security boundary: the manager's copyRegularFile revalidates on the
    /// open descriptor and enforces the cap on actual bytes read.
    nonisolated static func attachmentPrecheckProblem(
        path: String,
        maxBytes: Int = AppChatSocketServer.maxAttachmentBytes,
        label: String = "attachment"
    ) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else {
            return "\(label) not found: \(path)"
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return "\(label) is not a regular file (directory, device, or pipe): \(path)"
        }
        guard info.st_size <= off_t(maxBytes) else {
            return "\(label) too large (>\(maxBytes / 1_048_576) MB): \(path)"
        }
        return nil
    }

    /// Mirror of TerminalSession.renderActivity — tool names can leak what
    /// the conversation is about, so privacy mode degrades them.
    nonisolated static func activityDescription(
        _ activity: ConversationManager.TurnActivity, privacy: Bool
    ) -> String {
        switch activity.kind {
        case .thinking:
            return "thinking…"
        case .tools(let names):
            return privacy ? "working…" : names.joined(separator: ", ")
        }
    }

    /// Render one history message as a wire event, or nil when it isn't part
    /// of the visible conversation (synthetic triggers, empty tool-run
    /// shells). Pure — pinned by the selftest. Events are upserts by id: a
    /// queued mid-turn message is re-sent with queued=false once it enters
    /// history proper.
    nonisolated static func renderMessageEvent(_ message: Message, queued: Bool) -> [String: Any]? {
        let sent = message.sentFiles ?? []
        let silent = message.role == .assistant && BackgroundReply.isMarker(message.content)
        switch message.role {
        case .assistant:
            guard !silent || !sent.isEmpty else { return nil }
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasAttachments = !(message.imageFileNames.isEmpty
                && message.documentFileNames.isEmpty
                && message.generatedFilePaths.isEmpty)
            guard !text.isEmpty || hasAttachments || !sent.isEmpty else { return nil }
        case .user:
            // Ambient triggers (email arrivals, reminder fires, background
            // completions) are agent input, not the user speaking.
            guard message.kind == .userText else { return nil }
        }
        var text = silent ? "" : AppChatSubmit.shownText(message)
        // The other channel showed these below its files.
        for caption in sent.compactMap(\.caption) where !caption.isEmpty && !text.contains(caption) {
            text += (text.isEmpty ? "" : "\n\n") + caption
        }
        var event: [String: Any] = [
            "type": "message",
            "id": message.id.uuidString,
            "role": message.role.rawValue,
            "text": text,
            "ts": message.timestamp.timeIntervalSince1970,
            "queued": queued,
        ]
        let images = message.imageFileNames + sent.filter { $0.mimeType.hasPrefix("image/") }.map(\.storedName)
        let documents = message.documentFileNames + sent.filter { !$0.mimeType.hasPrefix("image/") }.map(\.storedName)
        if !images.isEmpty { event["images"] = images }
        if !documents.isEmpty { event["documents"] = documents }
        if !message.generatedFilePaths.isEmpty { event["generated"] = message.generatedFilePaths }
        if message.submission == .voice || message.voice == true { event["voice"] = true }
        if let origin = message.originChannel { event["origin"] = origin.kind.rawValue }
        return event
    }

    private func sendHello(to client: ClientHandle) {
        guard let manager else {
            client.send(["type": "error", "message": "agent not ready"])
            return
        }
        let media = manager.mediaDirectoryPaths
        let history = currentHistory(manager)
        var hello = AppChatWire.hello(version: adaCLIVersion, images: media.images, documents: media.documents,
                                      privacy: manager.isPrivacyModeEnabled, active: manager.isTurnActive,
                                      status: manager.statusMessage, target: history.target, epochs: history.epochs)
        hello["turn_started"] = manager.activeTurnStarted?.timeIntervalSince1970
        // Reserve the first position on this client's writer before any
        // live events. Snapshot rendering and sizing never block the actor.
        client.sendHello(hello, history: history, token: historyToken)
    }

    private func currentHistory(_ manager: ConversationManager) -> AppChatHistory {
        var epochs = (try? ChatEpochs.read()) ?? ChatEpochs(first: 0, last: 0, unsettled: true)
        if historyBlocked { epochs.unsettled = true }
        return AppChatHistory(target: try? AppChatTarget.current(), epochs: epochs,
                              messages: manager.messages, waiting: manager.pendingMidTurnMessages,
                              archive: manager.appFolder.appendingPathComponent("archive", isDirectory: true))
    }

    private func historyRequest(_ data: Data, ref: String?, client: ClientHandle, manager: ConversationManager) {
        typealias Refusal = AppChatWire.Refusal
        struct Request: Decodable {
            let ref: String
            let target: AppChatTarget
            let epoch: Int
            let cursor: String?
            let limit: Int
        }
        guard !manager.isPrivacyModeEnabled else { client.sendChat(Refusal.privacy.event(ref)); return }
        guard let request = try? JSONDecoder().decode(Request.self, from: data),
              !request.ref.isEmpty, request.ref.utf8.count <= 1024, request.limit > 0 else {
            client.sendChat(Refusal.malformed.event(ref))
            return
        }
        let history = currentHistory(manager)
        guard !history.epochs.unsettled, manager.historyLoadFailure == nil else {
            client.sendChat(Refusal.unavailable.event(ref))
            return
        }
        guard request.target == history.target,
              (history.epochs.first...history.epochs.last).contains(request.epoch) else {
            client.sendChat(Refusal.replaced.event(ref))
            return
        }
        guard client.historyTask == nil, client.pageWrite?.stopped != false else {
            client.sendChat(Refusal.busy.event(ref))
            return
        }
        let token = historyToken
        client.historyTask = Task.detached(priority: .utility) { [weak self] in
            let result: AppChatWire.Event
            do {
                result = try history.page(ref: request.ref, cursor: request.cursor, limit: request.limit)
            } catch let refusal as Refusal {
                result = refusal.event(ref)
            } catch {
                result = Refusal.unavailable.event(ref)
            }
            guard let self else { return }
            await MainActor.run {
                client.historyTask = nil
                guard self.clients.contains(where: { $0 === client }) else { return }
                if manager.isPrivacyModeEnabled {
                    client.sendChat(Refusal.privacy.event(ref))
                } else if token.stopped || self.historyBlocked || manager.historyLoadFailure != nil {
                    client.sendChat(Refusal.unavailable.event(ref))
                } else if (try? AppChatTarget.current()) != request.target ||
                            (try? ChatEpochs.read().first) != history.epochs.first {
                    client.sendChat(Refusal.replaced.event(ref))
                } else {
                    let pending = AcceptToken()
                    client.pageWrite = pending
                    client.sendHistory(result, token: token, pending: pending)
                }
            }
        }
    }

    // MARK: - Inbound requests

    private func handle(line: String, from client: ClientHandle) async {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else {
            client.send(["type": "error",
                         "message": "malformed request line (expected a JSON object with a \"type\")"])
            return
        }
        let ref = object["ref"] as? String
        #if os(macOS)
        if type == "assistant_create_prepare" || type == "assistant_create_hosts" || type == "assistant_create" ||
            type == "assistant_delete_prepare" || type == "assistant_delete" || type == "assistant_edit" ||
            HostLocalPicker.operation(type) != nil {
            // Keep the accepted handle alive in its ordered request loop.
            // Never authorize from Foundation's collapsed dictionary.
            guard let token = acceptToken, !token.stopped, clients.contains(where: { $0 === client }),
                  boundPath == Self.socketURL.path else { return }
            await HostLocalCreation.serve(data, type: type, ref: ref, manager: manager,
                                          client: client, listener: token)
            return
        }
        #endif
        if ["host_updates_report", "upgrade_authorize", "upgrade_permit", "upgrade_request", "upgrade_cancel", "upgrade_get"].contains(type),
           ref == nil {
            client.send(["type": type + "_result", "ok": false, "refused": "request_unreadable"])
            return
        }

        func ack(_ extra: [String: Any] = [:]) {
            var event: [String: Any] = ["type": "ack"]
            if let ref { event["ref"] = ref }
            for (key, value) in extra { event[key] = value }
            client.send(event)
        }
        func nack(_ message: String) {
            var event: [String: Any] = ["type": "nack", "error": message]
            if let ref { event["ref"] = ref }
            client.send(event)
        }

        if type == "transcribe" {
            let id = object["id"] as? String
            guard let request = AppChatTranscribe.decode(data) else {
                client.sendChat(AppChatTranscribe.Result.refused(.malformed, charged: false).event(ref: ref, id: id))
                return
            }
            guard let manager else {
                client.sendChat(AppChatTranscribe.Result.refused(.unsettled, charged: false).event(ref: ref, id: id))
                return
            }
            transcribe(request, id: id, manager: manager, client: client)
            return
        }

        if type == "submit" {
            let id = object["id"] as? String
            guard let request = AppChatSubmit.decode(data, object: object) else {
                client.sendChat(AppChatSubmit.Result.failed(.malformed).event(ref: ref, id: id))
                return
            }
            guard let manager else {
                client.sendChat(AppChatSubmit.Result.failed(.busy).event(ref: ref, id: id))
                return
            }
            let uuid = request.id
            let result: AppChatSubmit.Result
            if let reason = submissionRefusal(request, manager) {
                result = .failed(reason)
            } else if let pending = submissions[uuid] {
                Self.submitCheckpointForTesting?("waiting")
                result = await pending.value
            } else if let known = manager.knownSubmission(uuid) {
                result = known
            } else {
                let pending = Task { @MainActor in
                    defer { self.submissions[uuid] = nil }
                    return await self.submit(request, manager: manager)
                }
                submissions[uuid] = pending
                Self.submitCheckpointForTesting?("reserved")
                result = await pending.value
            }
            Self.submitCheckpointForTesting?("reply")
            client.sendChat(result.event(ref: ref, id: id))
            return
        }

        guard let manager else {
            nack("agent not ready")
            return
        }

        switch type {
        case "history":
            historyRequest(data, ref: ref, client: client, manager: manager)

        case "browser_settings":
            do {
                let url = try await BrowserSettingsHost.open(manager: manager)
                ack(["url": url])
            } catch { nack("Could not open browser settings: \(error.localizedDescription)") }

        case "menu":
            do {
                let url = try await MenuHost.open(manager: manager)
                ack(["url": url])
            } catch { nack("Could not open the menu: \(error.localizedDescription)") }

        case "settings_commit", "settings_commit_caller", PreparedChange.routePickerVerb:
            // (`settings_commit_caller`: a change with the caller's own
            // request id, which this owner admits under its commit token;
            // owners before 0.2.78 do not know the type and refuse it.)
            // A prepared change from a process that is not the owner
            // (KEYLESS_WEB_AND_LIVE_MENU plan B.6): committed by the one
            // settings writer; never blocks this client's request loop.
            guard let raw = object["change"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let change = try? PreparedChange.decode(data),
                  (type == PreparedChange.routePickerVerb
                    ? change.validRoutePickerChange : change.routePickerProvider == nil) else {
                nack("malformed settings change")
                return
            }
            // The save's result is owed to its caller: the teardown of an
            // accepted quit closes this socket only after the result is
            // written to it (inside that quit's deadline; registered in
            // this step, before the save can suspend). Without an accepted
            // quit this holds nothing up.
            let owed = HostQuit.shared.beginSave()
            Task { @MainActor in
                // Forwarded commits are always classified (D21: the
                // immediate policy is never taken from a request).
                let result = await manager.settingsWriter.commit(change, policy: .classify)
                var event: [String: Any] = ["type": "settings_result"]
                if let ref { event["ref"] = ref }
                for (k, v) in result.json { event[k] = v }
                client.send(event)
                await client.whenWritten()
                HostQuit.shared.endSave(owed)
            }

        case "settings_result":
            guard let id = object["request_id"] as? String else { nack("missing request_id"); return }
            var event: [String: Any] = ["type": "settings_result"]
            if let ref { event["ref"] = ref }
            if let result = manager.settingsWriter.lookup(id) {
                for (k, v) in result.json { event[k] = v }
            } else if let doc = try? SettingsPendingStore.read(),
                      let r = doc.lastResults.last(where: { $0.clientRequestId == id }) {
                event["state"] = r.state == "applied" || r.state == "persisted" ? "applied" : (r.state == "uncertain" ? "uncertain" : "refused")
                event["message"] = r.message ?? r.state
            } else if let doc = try? SettingsPendingStore.read(),
                      let staged = doc.slots.values.first(where: { $0.staged?.change.id == id || $0.active?.change.id == id }) {
                event["state"] = "pending"
                event["ticket"] = staged.staged?.ticket ?? staged.active?.ticket ?? ""
            } else {
                // Restart or eviction: still unknown, never "not applied".
                event["state"] = "uncertain"
                event["message"] = "no record of this request; the result is unknown"
            }
            client.send(event)

        case "settings_cancel":
            guard let ticket = object["ticket"] as? String else { nack("missing ticket"); return }
            // A store that cannot be read or written is a refusal with its
            // reason, never "not found" (the change may still be waiting).
            let outcome: String
            do { outcome = try SettingsWriter.cancelStaged(ticket: ticket) } catch {
                outcome = "The waiting change could not be cancelled: \(error)"
            }
            var event: [String: Any] = ["type": "settings_result", "state": outcome == "cancelled" ? "applied" : "refused", "message": outcome]
            if let ref { event["ref"] = ref }
            client.send(event)

        case "siwc":
            // Sign in with ChatGPT (SIWC plan §3.10): this daemon owns the
            // attempt; a pasted address stays inside this request.
            Task { @MainActor in
                var event = await SIWCRemote.handle(object)
                event["type"] = "siwc_result"
                if let ref { event["ref"] = ref }
                client.send(event)
            }

        // The phone app switch (PHONE_MENU_DEFAULT_ON_PLAN §3.5): read-only,
        // answered on or off, so a caller learns the running owner's state
        // instead of guessing it from its own environment or snapshot.
        case "phone_switch":
            var event = manager.phoneSwitchState()
            event["type"] = "phone_switch_result"
            if let ref { event["ref"] = ref }
            client.send(event)

        // The phone channel (stage S6): `briglia phone …` asks the running
        // assistant, which owns the phone link. With the switch off in this
        // process this is not a request type, as before.
        case "phone" where PhoneExperiment.isEnabled():
            var event = manager.phoneRemote(object)
            event["type"] = "phone_result"
            if let ref { event["ref"] = ref }
            client.send(event)

        // (0.2.80) With the switch off, `phone` is still not a request type,
        // except for a managing program's checked removal: its answer is
        // marked, so it is not taken for an older Briglia's.
        case "phone" where object["action"] as? String == "unpair_checked":
            var event = ConversationManager.uncheckedPhoneOff()
            event["type"] = "phone_result"
            if let ref { event["ref"] = ref }
            client.send(event)

        // Tool packs (toolchain plan §6.4): launchers, `briglia-toolchain`
        // and the terminal install ask this assistant's pack owner. Answered
        // at once; the install runs on its own thread.
        case "pack_request", "pack_status", "pack_invalidate", "pack_cancel", "python_env_rebuild":
            // Off the main actor: `pack_cancel` waits (bounded) for the
            // cancelled jobs to end.
            let request = PackOwnerSocket.Request(type: type, object: object)
            Thread.detachNewThread {
                var event = PackOwnerSocket.handle(request.type, request.object)
                event["type"] = "pack_result"
                if let ref { event["ref"] = ref }
                client.send(event)
            }

        // The official macOS apps (toolchain plan §26.3, §30.8): a child
        // process of this assistant (`__html-pdf`) asks it to install an
        // app a task needs. Answered at once; the install runs in the
        // assistant's install owner (joins a running one).
        case "macapp_request":
            // Decided by the install owner (plan §35.3), off this actor.
            let request = PackOwnerSocket.Request(type: type, object: object)
            Thread.detachNewThread {
                var event = MacAppInstallRequests.handle(request.object)
                event["type"] = "macapp_result"
                if let ref { event["ref"] = ref }
                client.send(event)
            }

        // The host contract: who this Briglia is and what it is doing
        // (read-only), coordinating updates, and ending it on request.
        case "host_updates_report", "upgrade_authorize", "upgrade_permit", "upgrade_request", "upgrade_cancel", "upgrade_get":
            let work = await manager.everyoneIsFree(for: type, object)
            var reply = manager.updateRequest(type, object, fd: client.fd, freeAt: work)
            reply["type"] = type + "_result"
            if let ref { reply["ref"] = ref }
            client.send(reply)

        case "host_status":
            #if os(macOS)
            var event: [String: Any]
            if HostDisplayActivity.requested(object) {
                let token = acceptToken
                event = await HostDisplayActivity.reply(session: {
                    guard token?.stopped == false else { return nil }
                    return HostDisplayActivity.live(manager)
                }, status: {
                    HostStatus.reply(manager: manager)
                })
                if token?.stopped != false || self.manager !== manager || Task.isCancelled {
                    event.removeValue(forKey: "display_activity")
                }
            } else {
                event = HostStatus.reply(manager: manager)
            }
            #else
            var event = HostStatus.reply(manager: manager)
            #endif
            event["type"] = "host_status_result"
            if let ref { event["ref"] = ref }
            client.send(event)

        case "quit", "quit_cancel":
            await HostQuit.shared.handle(type: type, object: object, ref: ref, manager: manager, client: client)

        case "ping":
            var event: [String: Any] = ["type": "pong"]
            if let ref { event["ref"] = ref }
            client.send(event)

        case "send":
            let text = (object["text"] as? String) ?? ""
            let rawPaths = (object["attachments"] as? [String]) ?? []
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty || !rawPaths.isEmpty else {
                nack("empty message")
                return
            }
            var urls: [URL] = []
            for raw in rawPaths {
                let path = (raw as NSString).expandingTildeInPath
                if let problem = Self.attachmentPrecheckProblem(path: path) {
                    nack(problem)
                    return
                }
                urls.append(URL(fileURLWithPath: path))
            }
            // Awaited in the request loop (not fire-and-forget) so the ack is
            // sent only AFTER the manager durably accepted the message —
            // history saved or mid-turn queue mirrored to disk. The app keeps
            // its composer text until this ack, so a crash, restore gate, or
            // refusal can no longer lose the message silently. sendFromApp
            // starts the turn without awaiting it, so the loop stays
            // responsive for stop/ping mid-turn; the attachment copy streams
            // off the main actor and is bounded by the size cap.
            switch await sendLegacy(text, attachments: urls, to: manager) {
            case .accepted:
                ack()
            case .queuedMidTurn:
                // Mid-turn early wake §3.8: same durability ack, plus the
                // flag that the message will reach the running turn.
                ack(["queued_mid_turn": true])
            case .heldForRecovery(let notice):
                // Durably held (history unreadable): same ack, plus the
                // explanation for the app to show.
                ack(["held_until_history_loads": true, "notice": notice])
            case .intercepted(let notice):
                // A ChatGPT sign-in address: taken by the sign-in, never
                // saved; the app shows the fixed answer.
                ack(["intercepted": true, "notice": notice])
            case .refused(let reason):
                nack(reason)
            }

        case "voice":
            guard let rawPath = object["path"] as? String, !rawPath.isEmpty else {
                nack("missing voice file path")
                return
            }
            let path = (rawPath as NSString).expandingTildeInPath
            if let problem = Self.attachmentPrecheckProblem(
                path: path, maxBytes: Self.maxVoiceBytes, label: "voice file") {
                nack(problem)
                return
            }
            // Transcription can take seconds — never block the request loop.
            // The app owns the file and deletes it after ack/nack. The ack is
            // sent only after the transcribed text was durably ACCEPTED by
            // the manager — a transcription that then fails to enqueue is an
            // honest nack, so the app keeps the recording visible as failed
            // instead of silently losing the note.
            Task { @MainActor in
                let result = await manager.transcribeAppVoice(
                    audioURL: URL(fileURLWithPath: path))
                switch result {
                case .success(let transcription):
                    switch await self.sendLegacy(transcription, to: manager) {
                    case .accepted:
                        ack(["transcription": transcription])
                    case .queuedMidTurn:
                        ack(["transcription": transcription, "queued_mid_turn": true])
                    case .heldForRecovery(let notice):
                        ack(["transcription": transcription, "held_until_history_loads": true, "notice": notice])
                    case .intercepted(let notice):
                        ack(["intercepted": true, "notice": notice])
                    case .refused(let reason):
                        nack(reason)
                    }
                case .failure(let error):
                    nack(error.userMessage)
                }
            }

        case "stop":
            if let refusal = await manager.stopFromApp() { nack(refusal) } else { ack() }

        case "command":
            guard let commandLine = (object["line"] as? String)?
                    .trimmingCharacters(in: .whitespaces),
                  commandLine.hasPrefix("/") else {
                nack("command must start with /")
                return
            }
            // Same shared command set the terminal and Telegram use. Runs
            // detached: some commands (e.g. /prune) take a while.
            // Delivery-aware: `command_result` is ENQUEUED on this client's
            // serial write queue before any follow-up notice of the command
            // is released (/stop visibility §4.2).
            Task { @MainActor in
                let command = Command(client)
                await Self.$command.withValue(command) {
                    await manager.handleTerminalCommand(commandLine) { responses in
                        var event: [String: Any] = [
                            "type": "command_result",
                            "handled": responses != nil,
                            "lines": responses ?? [],
                        ]
                        if let ref { event["ref"] = ref }
                        client.send(event)
                    } drainBeforeExit: {
                        // A coordinated /upgrade restarts in place: the queued
                        // result must reach the socket before the exec (S3-R2-4).
                        client.waitForPendingWrites(timeout: 2)
                    }
                }
                if command.resetAfterReply { client.resetHistory() }
            }

        default:
            nack("unknown request type \"\(type)\"")
        }
    }
}

// MARK: - Client handle

/// One connected client. Writes are serialized on a private queue so events
/// from any thread interleave whole-line; the writer never closes the fd —
/// on failure it shuts the socket down, the reader thread notices EOF, and
/// the MainActor cleanup path performs the single close.
final class ClientHandle: @unchecked Sendable {
    let id: Int
    let fd: Int32
    #if os(macOS)
    let readEnded = AppChatSocketServer.AcceptToken()
    #endif
    @MainActor var historyTask: Task<Void, Never>?
    @MainActor var pageWrite: AppChatSocketServer.AcceptToken?
    private let descriptorLock = NSLock()
    private let writeQueue: DispatchQueue
    private var writeFailed = false
    private var closed = false

    init(id: Int, fd: Int32) {
        self.id = id
        self.fd = fd
        self.writeQueue = DispatchQueue(label: "com.permaevidence.briglia.app-chat.write.\(id)")
    }

    /// Blocks until every event queued so far has been written (or failed),
    /// at most `timeout` seconds.
    func waitForPendingWrites(timeout: Double) {
        let done = DispatchSemaphore(value: 0)
        writeQueue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Returns once every event queued so far has been written (or
    /// failed), without blocking the caller's thread. Unbounded by itself:
    /// the caller's own limit applies.
    func whenWritten() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeQueue.async { continuation.resume() }
        }
    }

    /// Once removed from the chat audience no more writes can be queued.
    /// A stalled hello must never interleave with a private reply.
    func flushedForEnrollment() async -> Bool {
        let flushed = AppChatSocketServer.AcceptToken()
        writeQueue.async { [self] in
            if !closed && !writeFailed { flushed.stop() }
        }
        await whenWritten(timeout: 1)
        return flushed.stopped
    }

    /// The same, for at most `timeout` seconds.
    func whenWritten(timeout: Double) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
            func resume() {
                lock.lock()
                let waiting = continuation
                continuation = nil
                lock.unlock()
                waiting?.resume()
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = Once(continuation)
            writeQueue.async { once.resume() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume() }
        }
    }

    func send(_ event: [String: Any]) {
        send(event, whileCurrent: { true })
    }

    func send(_ event: [String: Any], whileCurrent: @escaping @Sendable () -> Bool) {
        enqueue(chat: false, whileCurrent: whileCurrent) { event }
    }

    func sendChat(_ event: [String: Any]) {
        enqueue { event }
    }

    func sendHistory(_ event: [String: Any], token: AppChatSocketServer.AcceptToken,
                     pending: AppChatSocketServer.AcceptToken? = nil) {
        enqueue(token: token, pending: pending) { event }
    }

    func sendHello(_ base: [String: Any], history: AppChatHistory, token: AppChatSocketServer.AcceptToken) {
        enqueue(token: token, withheld: base) { (try? history.hello(base)) ?? base }
    }

    private func enqueue(chat: Bool = true, token: AppChatSocketServer.AcceptToken? = nil,
                         pending: AppChatSocketServer.AcceptToken? = nil, withheld: [String: Any]? = nil,
                         whileCurrent: @escaping @Sendable () -> Bool = { true },
                         make: @escaping () -> [String: Any]) {
        writeQueue.async { [self] in
            defer { pending?.stop() }
            guard !writeFailed, !closed else { return }
            var active = token
            var data: Data
            do {
                if token?.stopped != true {
                    let event = make()
                    guard JSONSerialization.isValidJSONObject(event) else { return }
                    if chat { data = try AppChatWire.encode(event) }
                    else { data = try JSONSerialization.data(withJSONObject: event) }
                } else {
                    data = Data()
                }
                if token?.stopped == true {
                    // A hello is still owed to a management client, but its
                    // snapshot may have gone private during encoding.
                    guard var empty = withheld else { return }
                    active = nil
                    empty["history_withheld"] = true
                    data = try AppChatWire.encode(empty)
                }
            } catch {
                print("[AppChatSocket] dropped unencodable event")
                return
            }
            data.append(0x0A)
            // A queued reply can outlive its owner. End the stream without
            // claiming the operation failed or redirecting it to a new peer.
            guard whileCurrent() else {
                writeFailed = true
                shutdown(fd, Int32(SHUT_RDWR))
                return
            }
            let ok = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                var offset = 0
                var stalled: UInt64?
                while offset < raw.count {
                    let address = raw.baseAddress!.advanced(by: offset)
                    let n: Int
                    if let active {
                        guard let written = active.writeHistory(fd, address, raw.count - offset) else {
                            // Drop an unsent event. A truncated line cannot
                            // be followed by another event on this stream.
                            return offset == 0 && withheld == nil
                        }
                        n = written
                    } else {
                        n = write(fd, address, raw.count - offset)
                    }
                    if n < 0 {
                        if errno == EINTR { continue }
                        // EPIPE etc. (SIGPIPE is ignored process-wide)
                        guard errno == EAGAIN || errno == EWOULDBLOCK else { return false }
                        // Give up on a client that has read nothing for ten
                        // seconds, or its queue would grow for good.
                        let now = DispatchTime.now().uptimeNanoseconds
                        if now - (stalled ?? now) > 10_000_000_000 { return false }
                        stalled = stalled ?? now
                        var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        if poll(&item, 1, 100) < 0 && errno != EINTR { return false }
                        continue
                    }
                    if n == 0 { return false }
                    stalled = nil
                    offset += n
                }
                return true
            }
            if !ok {
                writeFailed = true
                shutdown(fd, Int32(SHUT_RDWR))  // wake the reader → cleanup
            }
        }
    }

    func resetHistory() {
        sendChat(AppChatWire.reset)
        shutdownConnection()
        // A peer that stopped reading can already have a blocked write.
        // Bound its drain without ever shutting down a reused descriptor.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.descriptorLock.lock()
            defer { self.descriptorLock.unlock() }
            if !self.closed { shutdown(self.fd, Int32(SHUT_RDWR)) }
        }
    }

    /// Half-close from the server side (stop()): wakes the reader thread,
    /// whose stream finish triggers the owning task's removeClient.
    func shutdownConnection() {
        writeQueue.async { [self] in
            guard !closed else { return }
            shutdown(fd, Int32(SHUT_RDWR))
        }
    }

    /// The single close, called exactly once from removeClient after the
    /// reader finished. Runs on the write queue so any queued events flush
    /// (or fail) before the fd number can be reused.
    func closeConnection() {
        writeQueue.async { [self] in
            guard !closed else { return }
            descriptorLock.lock()
            closed = true
            close(fd)
            descriptorLock.unlock()
        }
    }
}

/// Descriptors that `accept` makes are created without close-on-exec, and a
/// thread other than the one that execs makes them. Both sides take this
/// lock: the accepting side around `accept` and its flag, the exec path for
/// good right before its `execv`. So the image is never replaced with a
/// connection in it that the new image would hold and never read.
enum ExecDescriptors {
    private static let lock = NSLock()

    static func accepting<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Called once, by the path that is about to replace the image. Never
    /// released: either the exec follows, or the process ends.
    static func holdForExec() { lock.lock() }
}

extension AppChatSocketServer {
    private func submissionRefusal(_ request: AppChatSubmit, _ manager: ConversationManager) -> AppChatSubmit.Failure? {
        submissionRefusal(target: request.target, epoch: request.epoch, manager: manager)
    }

    private func submissionRefusal(target requested: AppChatTarget, epoch: Int, manager: ConversationManager) -> AppChatSubmit.Failure? {
        let target: AppChatTarget
        do { target = try AppChatTarget.current() }
        catch MachineDirectory.Failure.stale { return .replaced }
        catch { return .busy }
        guard requested == target else { return .replaced }
        guard !historyBlocked, !manager.replacingChatHistory, !manager.replacementRecoveryHeld,
              let epochs = try? ChatEpochs.read(), !epochs.unsettled else { return .unsettled }
        guard (epochs.first...epochs.last).contains(epoch) else { return .replaced }
        guard self.manager === manager, acceptToken?.stopped == false, manager.startupRecoveryDone,
              manager.isPolling, !manager.isStartingPolling, manager.runMode != .starting, !manager.isRestoringMind,
              !manager.admissionPaused, !manager.upgradeWorkerClosing, !HostQuit.shared.accepted else { return .busy }
        return nil
    }

    private func submit(_ request: AppChatSubmit, manager: ConversationManager) async -> AppChatSubmit.Result {
        let id = request.id
        let folder = manager.appFolder.appendingPathComponent("archive", isDirectory: true)
        let live = Set(manager.messages.map(\.id))
        let archived = try? await submitArchive.contains(id, in: folder, live: live)
        if let reason = submissionRefusal(request, manager) { return .failed(reason) }
        guard let archived else { return .failed(.history) }
        if archived { return .already(.conversation) }

        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.confirmed_text != true, CallbackPaste.looksLikeCallback(text) { return .failed(.signin) }
        let paths = request.attachments ?? []
        guard !text.isEmpty || !paths.isEmpty else { return .failed(.empty) }
        manager.browserSettingsAppIngress += 1
        defer { manager.browserSettingsAppIngress -= 1 }
        let copies: ConversationManager.AppCopies
        if paths.isEmpty {
            copies = .init()
        } else {
            if let bad = await Self.invalidAttachment(paths) { return .failed(.file, file: bad) }
            do {
                copies = try await manager.copyAppAttachments(paths.map { URL(fileURLWithPath: $0) },
                                                              policy: .appSocket, submitting: true)
            } catch let problem as ConversationManager.AttachmentFailure {
                if let reason = submissionRefusal(request, manager) { return .failed(reason) }
                return problem.disk ? .failed(.disk) : .failed(.file, file: problem.index)
            } catch { return .failed(.disk) }
        }

        func l(_ en: String, _ it: String) -> String { MenuEnvironment.defaultLanguage() == "it" ? it : en }
        let content = text.isEmpty ? l(AppChatSubmit.filesOnly[0], AppChatSubmit.filesOnly[1]) : text
        var message = Message(id: id, role: .user, content: content,
                              imageFileNames: copies.images.map(\.fileName), documentFileNames: copies.documents.map(\.fileName),
                              imageFileSizes: copies.images.map(\.fileSize), documentFileSizes: copies.documents.map(\.fileSize),
                              originChannel: ConversationManager.appChannelAddress)
        message.submission = request.voice == true ? .voice : .text
        if let reason = submissionRefusal(request, manager) {
            copies.discard()
            return .failed(reason)
        }
        // @Published fires on append, even if the write then fails. Only
        // publish the lists that survive the synchronous acceptance.
        admittingSubmission = true
        let result = manager.acceptSubmission(message)
        admittingSubmission = false
        broadcastNewMessages(manager.messages)
        broadcastQueuedMessages(manager.pendingMidTurnMessages)
        switch result {
        case .failed(.unknown, _), .stored, .already: break
        case .failed: copies.discard()
        }
        return result
    }

    nonisolated private static func invalidAttachment(_ paths: [String]) async -> Int? {
        for (index, path) in paths.enumerated() {
            var info = stat()
            guard path.hasPrefix("/"), !path.utf8.contains(0), stat(path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
                  info.st_size <= off_t(maxAttachmentBytes), access(path, R_OK) == 0 else { return index }
        }
        return nil
    }
}

extension AppChatSocketServer {
    private func resumeTranscriptions() {
        let waiting = waitingForReplacement
        waitingForReplacement.removeAll()
        for continuation in waiting { continuation.resume() }
    }

    private func waitForReplacement(_ manager: ConversationManager) async {
        while manager.replacingChatHistory && acceptToken?.stopped == false {
            await withCheckedContinuation { waitingForReplacement.append($0) }
        }
    }

    private func transcriptionRefusal(_ request: AppChatTranscribe, _ manager: ConversationManager) -> AppChatTranscribe.Code? {
        guard let reason = submissionRefusal(target: request.target, epoch: request.epoch, manager: manager) else { return nil }
        if reason == .replaced {
            if request.saved() != nil { try? FileManager.default.removeItem(at: request.sidecar) }
            return .replaced
        }
        return .unsettled
    }

    private func transcribe(_ request: AppChatTranscribe, id: String?, manager: ConversationManager, client: ClientHandle) {
        if let reason = transcriptionRefusal(request, manager) {
            client.sendChat(AppChatTranscribe.Result.refused(reason, charged: false).event(ref: request.ref, id: id))
            return
        }
        let pending: Task<AppChatTranscribe.Result, Never>
        if let running = transcriptions[request.id] {
            Self.submitCheckpointForTesting?("transcript-joined")
            pending = running
        } else {
            pending = Task { @MainActor in
                defer { self.transcriptions[request.id] = nil }
                if let reason = self.transcriptionRefusal(request, manager) { return .refused(reason, charged: false) }
                if let cached = request.saved() { return .transcript(cached.text) }
                guard manager.currentVoiceTranscriptionProvider() == .openAI else { return .refused(.provider, charged: false) }
                let result = await request.recognize()
                Self.submitCheckpointForTesting?("transcript-returned")
                // Replacement resets the socket. The app can still recover
                // the answer from disk if the original conversation survived.
                await self.waitForReplacement(manager)
                guard case .transcript(let text) = result else { return result }
                // It is paid for: keep it even while the assistant closes.
                // Only a replaced conversation has no use for it.
                if self.transcriptionRefusal(request, manager) == .replaced { return .refused(.replaced, charged: true) }
                let saved = AppChatTranscribe.Saved(id: request.id, target: request.target, epoch: request.epoch, text: text)
                do {
                    try PrivateStorage.writeAtomically(JSONEncoder().encode(saved), to: request.sidecar, mode: 0o600)
                } catch { return .refused(.disk, charged: true) }
                Self.submitCheckpointForTesting?("transcript-saved")
                return result
            }
            transcriptions[request.id] = pending
        }
        // Keep reading this connection while the provider runs. Each
        // waiter owns its own ref, even when the first client disconnects.
        Task { @MainActor in
            var result = await pending.value
            await self.waitForReplacement(manager)
            if self.transcriptionRefusal(request, manager) == .replaced {
                result = .refused(.replaced, charged: result.charged)
            }
            client.sendChat(result.event(ref: request.ref, id: id))
            Self.submitCheckpointForTesting?("transcript-replied")
        }
    }
}
