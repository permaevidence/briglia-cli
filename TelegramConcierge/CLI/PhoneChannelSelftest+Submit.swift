import ArgumentParser
import Foundation
import BrigliaLink
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PhoneChannelSelftest {
    static let submitGroup = "manager-submit"

    // A row owns both processes, the request bytes, files and preferences.
    static func submitStarts(only: String?) throws {
        defer { TestPrefsDomains.finalSweep() }
        var count = 0
        func row(_ check: String, _ point: String, restart: Bool = false) throws {
            if let only, only != check { return }
            let root = URL(fileURLWithPath: "/tmp/" + rootPrefix + String(UUID().uuidString.prefix(8)))
            let home = root.appendingPathComponent("home")
            let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
            defer {
                TestPrefsDomains.purge(domain)
                try? FileManager.default.removeItem(at: root)
            }
            let phases = point.hasPrefix("startup") ? ["seed", "fail", "restart"] : restart ? ["seed", "restart"] : ["live"]
            for phase in phases {
                let env = ["XDG_CONFIG_HOME": home.appendingPathComponent("config").path,
                           "XDG_DATA_HOME": home.appendingPathComponent("data").path,
                           Prefs.testSuitePrefixKey: domain + "-", "BRIGLIA_SUBMIT_POINT": point,
                           "BRIGLIA_SUBMIT_PHASE": phase, "BRIGLIA_BLOB_GUARD": "1"]
                let child = try runChild(only: [submitGroup], stopAfter: nil, phone: point == "mixed",
                                         root: root, domain: domain, adding: env)
                let ok = (phase == "seed" || phase == "fail") ? child.signalled && child.status == SIGKILL
                                         : !child.signalled && child.status == 0
                guard ok else {
                    print("✖ \(check) \(point) \(phase) status \(child.status)")
                    throw ExitCode(1)
                }
            }
            count += 1
            print("✔ \(check) \(point)")
        }
        try row("SU1", "concurrent")
        for point in ["archived", "merged"] { try row("SU2", point, restart: true) }
        for point in ["followup", "legacy", "typed", "startupSave", "startupRecord"] { try row("SU3", point, restart: true) }
        try row("SU4", "recordFailure")
        for point in ["epoch", "target", "unsettled"] { try row("SU5", point) }
        try row("SU6", "uncertain")
        for point in ["reserved", "copy", "record", "renamed", "reply", "accepted", "queued", "queuedSetup", "delivered", "answered"] {
            try row("SU7", point, restart: true)
        }
        for point in ["disk", "queueDisk", "setupDisk", "held", "first", "index", "wire", "signin", "disconnect", "mixed"] {
            try row("SU8", point)
        }
        try row("SU10", "files")
        try row("TR1", "audio-join")
        for point in ["returned", "saved", "replied", "lost"] { try row("TR2", "audio-" + point, restart: true) }
        for point in ["before", "denied", "after", "empty", "disk", "provider", "file", "legacy"] {
            try row("TR3", "audio-" + point)
        }
        for point in ["abort", "replace"] { try row("TR4", "audio-" + point) }
        try row("TR5", "audio-submit")
        try row("TR6", "audio-closing")
        try row("CH1", "audience")
        try row("CH2", "wire-files")
        try row("CH3", "sent-files")
        try row("CH4", "file-failure")
        for point in ["wipe", "import", "wipeSetup", "importSetup"] { try row("SU9", point, restart: true) }
        guard count > 0 else { throw ExitCode(2) }
        print("All \(count) submit checks passed")
    }

    @MainActor func submitChild() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HOME"], path.contains(Self.rootPrefix),
              ProcessInfo.processInfo.processName.hasPrefix(Self.linkName),
              let point = env["BRIGLIA_SUBMIT_POINT"], let phase = env["BRIGLIA_SUBMIT_PHASE"] else { throw ExitCode(2) }
        let home = URL(fileURLWithPath: path)
        try SelftestFolders.use(home)
        AdaCLI.prepareIO()
        try StoragePaths.ensureRootsChecked()
        FileDescriptionsStore._testStoreURL = home.appendingPathComponent("descriptions.json")
        _ = try MachineDirectory().prepare(wait: 0)
        let h = MidturnHarness(only: nil)
        if point == "mixed" {
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
            let log = TransportLog()
            try await h.runPhoneChannel([Self.submitGroup], log, group)
            try await group.shutdownGracefully()
            guard Self.summary(log) == 0 else { throw ExitCode(1) }
            return
        }
        h.server = try CaptureServer()
        defer { h.server.stop() }
        h.server.script(Array(repeating: MidturnHarness.chatText("loopback reply"), count: 6))
        let setup = point == "setupDisk" || point.hasSuffix("Setup")
        if !setup { try h.configureProvider() }
        let manager = ConversationManager(deferStartup: true)
        manager.shouldResumePollingOnLaunch = false
        try MindRoomReplacement.recover()
        await manager.startAfterRoomRecovery()
        await manager._testPrepareScriptedProvider(apiKey: h.apiKey)
        if phase == "fail" {
            if point == "startupRecord" { ConversationManager.activeTurnMarkerWriteFaultForTesting = { true } }
            else { ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) } }
        }
        if phase == "restart" || phase == "fail" {
            await manager.startPolling()
            guard manager.startupRecoveryDone, await manager._testAwaitIdle(timeout: 20) else { throw ExitCode(2) }
        } else {
            // Keep the poll loop out of the deterministic write failures.
            if phase == "seed" { manager.runMode = .full }
            manager.isPolling = true
            manager.startupRecoveryDone = true
            manager.midTurnQueueFileLeadsMemory = false
        }
        defer { manager.stopPolling() }
        let server = AppChatSocketServer()
        server.start(manager: manager)
        defer { server.stop() }
        let peer = try await AppChatHistorySelftest.Peer.open()
        let test = SubmitTest(manager: manager, home: home, peer: peer)
        if point.hasPrefix("audio-") { try await test.audio(point, phase: phase, h: h) }
        else if point == "audience" { try await test.audience() }
        else if point == "wire-files" { try await test.fileWire(h) }
        else if point == "sent-files" || point == "file-failure" { try await test.sentFiles(failCopy: point == "file-failure") }
        else if phase == "live" { try await test.live(point) }
        else if phase == "restart" { try await test.retry(point) }
        else if phase == "fail" {
            try test.once(queued: true)
            try await peer.expect(test.request(), "already", state: "queued")
            try test.check(h.server.completeRequests.isEmpty && !manager._testIsActive, "failed startup ran the batch")
            SubmitTest.die()
        } else { try await test.seed(point) }
    }
}

@MainActor
struct SubmitTest {
    typealias Event = AppChatWire.Event
    typealias Peer = AppChatHistorySelftest.Peer
    let manager: ConversationManager
    let home: URL
    let peer: Peer
    let id = UUID(uuidString: "ABCDEF00-0000-4000-8000-000000000001")!
    var saved: URL { home.appendingPathComponent("request.json") }
    var source: URL { home.appendingPathComponent("sample.pdf") }
    var destination: URL { manager.documentsDirectory.appendingPathComponent("sample.pdf") }
    var archive: AppChatHistorySelftest { AppChatHistorySelftest() }

    func request(file: Bool = false) throws -> Event {
        var request: Event = ["type": "submit", "id": id.uuidString, "ref": "first", "text": "Mac question"]
        request["target"] = peer.hello["target"]
        request["epoch"] = peer.epochs["last"]
        if file {
            try Data(repeating: 65, count: 8 * 1024 * 1024).write(to: source)
            request["attachments"] = [source.path]
        }
        return request
    }

    func check(_ ok: Bool, _ why: String) throws {
        if !ok { throw ValidationError(why) }
    }

    func disk(_ url: URL) throws -> [Message] {
        guard try AssistantRoom.Disk.exists(url) else { return [] }
        return try JSONDecoder().decode([Message].self, from: Data(contentsOf: url))
    }

    func once(queued: Bool = false) throws {
        let history = try disk(manager.conversationFileURL)
        let waiting = try disk(manager.pendingMidTurnFileURL)
        let copies = (history + waiting).filter { $0.id == id }
        try check(copies.count == 1 && copies.first?.submission != nil &&
                  waiting.contains { $0.id == id } == queued, "expected one durable copy in the right store")
    }

    nonisolated static func die() -> Never {
        kill(getpid(), SIGKILL)
        while true { sleep(10) }
    }

    func seed(_ point: String) async throws {
        let request = try self.request(file: point == "copy")
        try AppChatWire.encode(request).write(to: saved)
        AppChatSocketServer.submitCheckpointForTesting = { step in if step == point { Self.die() } }
        if point == "record" {
            let url = manager.activeTurnMarkerFileURL, expected = id
            ConversationManager.historyWriteFaultForTesting = {
                let marker = try JSONDecoder().decode(ConversationManager.ActiveTurnMarker.self, from: Data(contentsOf: url))
                guard marker.triggerMessageId == expected else { throw ExitCode(2) }
                Self.die()
            }
        }
        if point == "renamed" { ConversationManager.historyPostWriteFaultForTesting = { Self.die() } }
        if point.hasPrefix("import") {
            manager.messages = [Message(role: .user, content: "imported")]
            try check(manager.saveConversation(), "seed import")
            try await MindExportService.shared.exportMind(to: home.appendingPathComponent("backup.mind"))
            manager.messages = []
            try check(manager.saveConversation(), "clear seed history")
        }
        let replacing = point.hasPrefix("import") || point.hasPrefix("wipe")
        let queued = replacing || point.hasPrefix("startup") || point.hasPrefix("queued") ||
            ["followup", "typed", "legacy", "delivered"].contains(point)
        if queued { manager._testSetActiveRunPlaceholder(true) }
        if ["legacy", "typed", "delivered"].contains(point) {
            let trigger = Message(role: .user, content: "prior request")
            manager._testSeedHistory([trigger])
            manager.activeTurnTriggerMessage = trigger
            manager._testWriteActiveTurnMarker(for: trigger)
        }
        if point == "accepted" {
            // Hold the first model call until the socket has acknowledged
            // and the same ID has been looked up again.
            manager.turnResponseForTesting = {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                throw CancellationError()
            }
        }
        try await peer.expect(request, queued ? "queued" : "accepted")
        try once(queued: queued)
        try await peer.expect(request, "already", state: queued ? "queued" : "conversation")
        if point == "accepted" || point.hasPrefix("queued") || point.hasPrefix("startup") { Self.die() }
        if replacing {
            manager._testSetActiveRunPlaceholder(false)
            if point.hasSuffix("Setup") {
                manager.runMode = .setup
                manager.pendingMidTurnMessages = []
                manager.loadMidTurnQueueForSetup()
                try check(manager.setupLoadedMidTurnIds.contains(id), "setup loaded the queue")
            }
            let at = point.hasPrefix("import") ? "after-conversation.json" : "committed"
            try await ChatEpochs.$checkpoint.withValue({ step in if step == at { Self.die() } }) {
                if point.hasPrefix("import") { _ = await manager.performMindImport(from: home.appendingPathComponent("backup.mind")) }
                else { _ = await manager.deleteAllMemory() }
            }
            throw ValidationError("replacement never reached its checkpoint")
        }
        if queued {
            let observer = try await Peer.open()
            if point != "delivered" { ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) } }
            if point == "followup" {
                manager._testSetActiveRunPlaceholder(false)
                manager.drainQueuedFollowUp()
            } else {
                MidTurnDelivery.overrideForTesting = point != "legacy"
                var results = [ToolResultMessage(toolCallId: "test", content: "tool output")]
                manager.deliverMidTurnMessages(into: &results)
                try check((!results[0].harnessAnnotations.isEmpty) == (point == "delivered") &&
                          results[0].content == "tool output", "delivery before history save")
            }
            let waiting = point != "delivered"
            try once(queued: waiting)
            try await peer.expect(request, "already", state: waiting ? "queued" : "conversation")
            if waiting {
                try await observer.noMessages()
            } else {
                let event = try await observer.read("message")
                try check(event["id"] as? String == id.uuidString && event["queued"] as? Bool == false,
                          "missing final delivery")
            }
            let page = try await peer.page()
            let rows = (page["messages"] as? [Event] ?? []).filter { $0["id"] as? String == id.uuidString }
            try check(rows.count == 1 && rows.first?["queued"] as? Bool == waiting, "wrong status in history")
            Self.die()
        }

        guard await manager._testAwaitIdle(timeout: 20), manager.messages.contains(where: { $0.content == "loopback reply" })
        else { throw ValidationError("missing model answer") }
        try await peer.expect(request, "already", state: "conversation")
        if point == "answered" { Self.die() }
        guard point == "archived" || point == "merged" else { throw ValidationError("missed kill point") }
        let messages = manager.messages
        let part = try archive.chunk(messages, in: archive.folder)
        try archive.publish([part], in: archive.folder)
        manager.messages = []
        try check(manager.saveConversation(), "remove published prefix")
        try await peer.expect(request, "already", state: "conversation")
        if point == "merged" {
            let merged = try archive.chunk([archive.message(77)] + messages, in: archive.folder, merged: true)
            try archive.publish([merged], in: archive.folder)
            try FileManager.default.removeItem(at: archive.folder.appendingPathComponent(part.rawContentFileName))
            try await peer.expect(request, "already", state: "conversation")
        }
        Self.die()
    }

    func retry(_ point: String) async throws {
        guard let request = try JSONSerialization.jsonObject(with: Data(contentsOf: saved)) as? Event else { throw ExitCode(2) }
        if point.hasPrefix("wipe") || point.hasPrefix("import") {
            try await peer.expect(request, "refused", code: "replaced")
            let page = try await peer.page()
            let rows = page["messages"] as? [Event] ?? []
            try check(manager.runMode == (point.hasSuffix("Setup") ? .setup : .full) &&
                      !rows.contains { $0["id"] as? String == id.uuidString } &&
                      !FileManager.default.fileExists(atPath: manager.pendingMidTurnFileURL.path) &&
                      manager.pendingMidTurnMessages.isEmpty && manager.setupLoadedMidTurnIds.isEmpty,
                      "old message survived replacement")
            return
        }
        if point == "queuedSetup" {
            try await peer.expect(request, "already", state: "queued")
            try once(queued: true)
            try check(manager.runMode == .setup && manager.setupLoadedMidTurnIds.contains(id), "setup lost the queue")
            return
        }
        let new = ["reserved", "copy", "record"].contains(point)
        try await peer.expect(request, new ? "accepted" : "already", state: new ? nil : "conversation")
        try await peer.expect(request, "already", state: "conversation")
        let page = try await peer.page()
        let rows = page["messages"] as? [Event] ?? []
        try check(rows.filter { $0["id"] as? String == id.uuidString }.count == 1, "restart duplicated or lost the question")
        if point == "archived" || point == "merged" {
            try check(!manager.messages.contains { $0.id == id }, "a second copy in live history")
        } else { try once() }
    }
}

extension AppChatHistorySelftest.Peer {
    func expect(_ request: AppChatWire.Event, _ outcome: String, state: String? = nil, code: String? = nil,
                sent: Bool = false) async throws {
        if !sent { send(request) }
        let reply = try await read(code == nil ? "ack" : "nack", ref: request["ref"] as? String)
        guard reply["id"] as? String == request["id"] as? String, reply["outcome"] as? String == outcome,
              reply["state"] as? String == state, reply["code"] as? String == code,
              (outcome != "held" && state != "held") || reply["notice"] as? String != nil else {
            throw ValidationError("expected \(outcome), got \(reply)")
        }
        if let code {
            let retry = ["busy", "unsettled", "history", "disk", "unknown"].contains(code)
            guard reply["retry"] as? Bool == retry else { throw ValidationError("retry for \(code)") }
        }
    }
}

extension SubmitTest {
    func live(_ point: String) async throws {
        switch point {
        case "concurrent", "epoch", "target", "unsettled", "held": try await duringCopy(point)
        case "recordFailure", "disk", "queueDisk", "setupDisk", "uncertain": try await failures(point)
        case "wire": try await wire()
        case "disconnect":
            manager._testSetActiveRunPlaceholder(true)
            let request = try self.request()
            do {
                let lost = try await Peer.open()
                lost.send(request)
            }
            let event = try await peer.read("message")
            try check(event["id"] as? String == id.uuidString, "delivery after disconnect")
            let reconnected = try await Peer.open()
            try await reconnected.expect(request, "already", state: "queued")
            try once(queued: true)
        case "files":
            manager._testSetActiveRunPlaceholder(true)
            let observer = try await Peer.open()
            var request = try self.request(file: true)
            request["text"] = ""
            try await peer.expect(request, "queued")
            let waiting = try await observer.read("message")
            try check(waiting["id"] as? String == id.uuidString && waiting["queued"] as? Bool == true &&
                      waiting["text"] as? String == "" && waiting["documents"] as? [String] == ["sample.pdf"],
                      "words nobody wrote beside the file")
            try check(manager.pendingMidTurnMessages.first?.content.isEmpty == false, "the assistant isn't told about the file")
            // It leaves the queue while another message stays there.
            manager.pendingMidTurnMessages.append(Message(role: .user, content: "still waiting"))
            guard let message = manager.pendingMidTurnMessages.first else { throw ValidationError("empty queue") }
            manager.messages.append(message)
            manager.pendingMidTurnMessages.removeAll { $0.id == id }
            try check(manager.saveConversation(), "save")
            let other = try await observer.read("message")
            try check(other["text"] as? String == "still waiting", "wrong order")
            let taken = try await observer.read("message")
            try check(taken["id"] as? String == id.uuidString && taken["queued"] as? Bool == false &&
                      taken["text"] as? String == "", "still shown as waiting")
        case "first":
            // The first part waits for its summary, or its summary failed. Nothing is archived yet, and sending goes on.
            let old = archive.message(41)
            manager.messages = [old]
            _ = try archive.chunk([old], in: archive.folder)
            try PrivateStorage.writeAtomically(Data("{}".utf8), to: archive.folder.appendingPathComponent("pending_chunks.json"))
            let request = try self.request()
            try await peer.expect(request, "accepted")
            try await peer.expect(request, "already", state: "conversation")
            try check(manager.messages.first?.id == old.id && manager.messages.filter { $0.id == id }.count == 1, "not once after the older one")
        case "index":
            let request = try self.request()
            _ = try archive.chunk([archive.message(42)], in: archive.folder)
            try await peer.expect(request, "refused", code: "history")
            try Data("{".utf8).write(to: archive.index)
            try await peer.expect(request, "refused", code: "history")
            try check(manager.messages.isEmpty && manager.pendingMidTurnMessages.isEmpty, "accepted beside damaged archive")
            try archive.publish([], in: archive.folder)
            try await peer.expect(request, "accepted")
        case "signin":
            var request = try self.request(file: true)
            request["text"] = "Example http://localhost/auth/callback?error=example"
            try await peer.expect(request, "signin", code: "signin")
            try check(!FileManager.default.fileExists(atPath: destination.path) && manager.messages.isEmpty &&
                      manager.pendingMidTurnMessages.isEmpty, "intercepted text or file stored")
            manager._testSetActiveRunPlaceholder(true)
            request["confirmed_text"] = true
            try await peer.expect(request, "queued")
            try once(queued: true)
            try check(try Data(contentsOf: source) == Data(contentsOf: destination), "confirmed file differs")
            try FileManager.default.removeItem(at: source)
            request["confirmed_text"] = nil
            try await peer.expect(request, "already", state: "queued")
        default: throw ExitCode(2)
        }
    }

    func duringCopy(_ point: String) async throws {
        let request = try self.request(file: true)
        let second = try await Peer.open()
        let started = TransportFlag(), copying = TransportFlag()
        AppChatSocketServer.submitCheckpointForTesting = { step in
            if step == "waiting" { copying.turnOff() }
            if step == "copy" {
                started.turnOff()
                let deadline = Date().addingTimeInterval(5)
                while copying.isOn && Date() < deadline { usleep(1000) }
            }
        }
        defer {
            copying.turnOff()
            AppChatSocketServer.submitCheckpointForTesting = nil
        }
        if point != "held" { manager._testSetActiveRunPlaceholder(true) }
        peer.send(request)
        try check(await transportEventually(5) { !started.isOn }, "copy never started")
        if point == "held" {
            // History fails after the ID lookup. A different ID must
            // now wait, but the first one can be safely held and retried.
            try Data("{".utf8).write(to: manager.conversationFileURL)
            manager.loadConversation()
            copying.turnOff()
            try await peer.expect(request, "held", sent: true)
            try await peer.expect(request, "already", state: "held")
            var other = request
            other["id"] = UUID().uuidString
            try await second.expect(other, "refused", code: "history")
            let waiting = try disk(manager.pendingMidTurnFileURL)
            try check(waiting.map(\.id) == [id] && !manager._testIsActive, "held exactly once")
            return
        }
        if point == "concurrent" {
            var again = request
            again["ref"] = "second"
            second.send(again)
            try await peer.expect(request, "queued", sent: true)
            try await second.expect(again, "queued", sent: true)
            try once(queued: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: manager.documentsDirectory.path)
            try check(names.filter { $0.hasPrefix("sample") } == ["sample.pdf"], "made more than one copy")
            try check(try Data(contentsOf: source) == Data(contentsOf: destination), "short copy")
            return
        }
        if point == "target" {
            let paths = AssistantRegistry.Paths.live
            var directory = try MachineDirectory.solo(paths, name: "Fixture", initialize: false)
            directory.records[0].generation = UUID().uuidString.lowercased()
            try PrivateStorage.writeAtomically(MachineDirectory.encodedSolo(directory), to: paths.firstAssistant)
        } else if point == "epoch" {
            try ReplacementEpoch.advance()
        } else {
            try ChatEpochs(first: 0, last: 0, unsettled: true).save()
        }
        copying.turnOff()
        try await peer.expect(request, "refused", code: point == "unsettled" ? "unsettled" : "replaced", sent: true)
        try check(manager.pendingMidTurnMessages.isEmpty && !FileManager.default.fileExists(atPath: destination.path),
                  "wrong destination accepted or retained a file")
    }

    func failures(_ point: String) async throws {
        let request = try self.request(file: point != "disk")
        let observer = try await Peer.open()
        let history = manager.conversationFileURL
        let parked = home.appendingPathComponent("parked")
        let queued = point == "queueDisk"
        if queued { manager._testSetActiveRunPlaceholder(true) }
        switch point {
        case "uncertain":
            ConversationManager.historyPostWriteFaultForTesting = {
                try FileManager.default.moveItem(at: history, to: parked)
                try Data("{".utf8).write(to: history)
                throw CocoaError(.fileWriteUnknown)
            }
            try await peer.expect(request, "uncertain", code: "unknown")
            ConversationManager.historyPostWriteFaultForTesting = nil
            try await peer.expect(request, "uncertain", code: "unknown")
            try check(try Data(contentsOf: source) == Data(contentsOf: destination), "removed the only copy")
            try FileManager.default.removeItem(at: history)
            try FileManager.default.moveItem(at: parked, to: history)
            try await peer.expect(request, "already", state: "conversation")
            try once()
            return
        case "recordFailure":
            ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
        case "queueDisk":
            ConversationManager.heldQueueWriteFaultForTesting = true
        case "disk":
            // Also cover a real permission failure where the test user is
            // subject to directory permissions.
            let folder = manager.appFolder.path
            if geteuid() != 0 {
                guard chmod(folder, 0o500) == 0 else { throw ExitCode(2) }
                do {
                    defer { _ = chmod(folder, 0o700) }
                    try await peer.expect(request, "refused", code: "disk")
                }
            }
            fallthrough
        default:
            ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) }
        }
        try await peer.expect(request, "refused", code: "disk")
        try await observer.noMessages()
        try check(!FileManager.default.fileExists(atPath: destination.path) && manager.messages.isEmpty &&
                  manager.pendingMidTurnMessages.isEmpty && (queued || !manager._testIsActive), "a refused message escaped")
        ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
        ConversationManager.heldQueueWriteFaultForTesting = false
        ConversationManager.historyWriteFaultForTesting = nil
        if queued { ConversationManager.heldQueuePostWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) } }
        else { ConversationManager.historyPostWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) } }
        try await peer.expect(request, queued ? "queued" : "accepted")
        ConversationManager.historyPostWriteFaultForTesting = nil
        ConversationManager.heldQueuePostWriteFaultForTesting = nil
        try await peer.expect(request, "already", state: queued ? "queued" : "conversation")
        try once(queued: queued)
    }

    func wire() async throws {
        var request = try self.request()
        manager.startupRecoveryDone = false
        try await peer.expect(request, "refused", code: "busy")
        manager.startupRecoveryDone = true
        for field in ["id", "text", "target", "epoch", "voice", "confirmed_text", "attachments"] {
            var wrong = request
            wrong[field] = NSNull()
            if field == "id" { wrong[field] = "invalid" }
            try await peer.expect(wrong, "refused", code: "malformed")
        }
        request["text"] = " "
        try await peer.expect(request, "refused", code: "empty")
        request["attachments"] = [home.appendingPathComponent("absent").path]
        peer.send(request)
        let failure = try await peer.read("nack", ref: "first")
        try check(failure["code"] as? String == "file" && failure["file"] as? Int == 0, "missing file index")

        manager.isPrivacyModeEnabled = true
        let hidden = try await Peer.open()
        try checkCommands(peer.hello, phone: false)
        try checkCommands(hidden.hello, phone: false)
        manager._testSetActiveRunPlaceholder(true)
        request["attachments"] = nil
        request["voice"] = true
        request["text"] = "/stop"
        try await hidden.expect(request, "queued")
        try await hidden.noMessages()
        manager.isPrivacyModeEnabled = false
        let visible = try await hidden.read("message")
        try check(visible["voice"] as? Bool == true && visible["id"] as? String == id.uuidString &&
                  visible["text"] as? String == "/stop", "voice text was interpreted as a command")
        try once(queued: true)
        manager._testSetActiveRunPlaceholder(false)
        manager.runMode = .setup
        try await legacyWire()
    }

    func checkCommands(_ hello: Event, phone: Bool) throws {
        let names = ControlCommand.allCases.filter { command in
            command != .room && (phone || ![ControlCommand.phones, .telefoni, .unpair].contains(command))
        }.map { "/" + $0.rawValue }.sorted()
        try check(hello["commands"] as? [String] == names, "incomplete command list")
        for name in names {
            let token = manager.commandToken(from: name.uppercased() + "@assistant words")
            try check(ControlCommand.resolve(token, room: false, phone: phone)?.rawValue == String(name.dropFirst()),
                      "dispatcher did not recognize \(name)")
        }
    }

    func legacyWire() async throws {
        let ok = await Task.detached {
            guard var client = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) else { return false }
            defer { client.closeConnection() }
            guard client.readEvent(ofType: "hello") != nil else { return false }
            client.sendLine(["type": "send", "text": "old app"])
            client.sendLine(["type": "voice"])
            let until = Date().addingTimeInterval(5)
            let ack = Data("{\"type\":\"ack\"}\n".utf8)
            let nack = Data("{\"type\":\"nack\",\"error\":\"missing voice file path\"}\n".utf8)
            let reverse = Data("{\"error\":\"missing voice file path\",\"type\":\"nack\"}\n".utf8)
            let row = Data("\"text\":\"old app\"".utf8)
            while Date() < until {
                // Released clients read the ack first, then the message itself.
                if let message = client.buffer.range(of: row) {
                    guard let first = client.buffer.range(of: ack), first.lowerBound < message.lowerBound else { return false }
                    if client.buffer.range(of: nack) != nil || client.buffer.range(of: reverse) != nil { return true }
                }
                var item = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
                guard poll(&item, 1, 5000) > 0 else { return false }
                var bytes = [UInt8](repeating: 0, count: 8192)
                let n = recv(client.fd, &bytes, bytes.count, 0)
                guard n > 0 else { return false }
                client.buffer.append(contentsOf: bytes.prefix(n))
            }
            return false
        }.value
        try check(ok, "legacy send or voice: bytes or order changed")
    }
}

extension PhoneManagerLab {
    func mixedSubmission() async throws {
        let manager = await fresh()
        guard let phone = await pair(manager) else { throw ValidationError("pairing") }
        manager.isPolling = true
        manager.startupRecoveryDone = true
        manager._testSetActiveRunPlaceholder(true)
        let socket = AppChatSocketServer()
        socket.start(manager: manager)
        defer { socket.stop() }
        let peer = try await AppChatHistorySelftest.Peer.open()
        _ = try await phone.simulator.say("phone question")
        guard await transportEventually(15, { self.outcomes == ["queued"] }) else { throw ValidationError("phone receipt") }
        let telegram = InboundItem(content: "Telegram question", origin: MidturnHarness.inboundTelegramOrigin)
        _ = await manager.acceptInbound(telegram, via: InboundTransportLog().transport())
        let test = SubmitTest(manager: manager, home: StoragePaths.dataRoot, peer: peer)
        try test.checkCommands(peer.hello, phone: true)
        let request = try test.request()
        try await peer.expect(request, "queued")
        let queued = try test.disk(manager.pendingMidTurnFileURL)
        guard queued.count == 3 else { throw ValidationError("missing queued message") }
        h.server.script([MidturnHarness.chatText("combined answer")])
        manager._testSetActiveRunPlaceholder(false)
        manager.drainQueuedFollowUp()
        guard case .readable(let marker) = manager.readActiveTurnMarkerState() else { throw ValidationError("turn record") }
        let phoneOnly = marker.phoneQuestions?.map(\.id) == [queued[0].id]
        _ = await manager._testAwaitIdle()
        let delivered = savedHistory().filter { $0.role == .user }
        log.check("one receipt and one copy of each question", phoneOnly && outcomes == ["queued"] &&
                  delivered.map(\.id) == [queued[0].id, telegram.message.id, test.id] &&
                  delivered.map(\.content) == ["phone question", "Telegram question", "Mac question"] &&
                  !FileManager.default.fileExists(atPath: manager.pendingMidTurnFileURL.path))
    }
}
