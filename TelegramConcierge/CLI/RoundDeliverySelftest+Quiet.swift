import Foundation

extension MidturnHarness {
    func quietSection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-\(UUID())")
        let oldContext = MultiAssistant.contextOverrideForTesting
        let oldRoom = RoomTool.currentForTesting
        let oldClock = MultiAssistant.nowOverrideForTesting
        let oldTyped = MidTurnDelivery.overrideForTesting
        MidTurnDelivery.overrideForTesting = true
        defer {
            MidTurnDelivery.overrideForTesting = oldTyped
            MultiAssistant.contextOverrideForTesting = oldContext
            RoomTool.currentForTesting = oldRoom
            MultiAssistant.nowOverrideForTesting = oldClock
            ConversationManager.roundDeliveryInterleaveForTesting = nil
            ToolExecutor.clearPendingToolOutputs()
            try? FileManager.default.removeItem(at: root)
        }
        try PrivateStorage.ensureDirectory(root)
        let file = root.appendingPathComponent("result.txt")
        try PrivateStorage.writeAtomically(Data("synthetic".utf8), to: file)
        try await quietAmbient(file)
        try await quietRecoveredJob()

        let fixture = try AssistantRoomSelftest.Fixture(root.appendingPathComponent("room"))
        let sender = try fixture.open(0)
        let receiver = try fixture.open(3)
        try receiver.humanSpoke()
        check("quiet no monitor files before first room activity",
              !FileManager.default.fileExists(atPath: receiver.disk.root.path))
        MultiAssistant.contextOverrideForTesting = .init(
            paths: .init(shared: fixture.paths.root),
            me: .init(profile: "d", displayName: "Dune", lease: UUID().uuidString, incarnation: UUID().uuidString),
            peers: [.init(profile: "default", displayName: "Aster", leaseDirectory: nil, stateRoots: [])])
        RoomTool.currentForTesting = receiver
        try await quietPeer(sender, file)
        try await quietLateQuestion(sender)
        try await quietJoined(sender, responses: false)
        let restore = try useResponses()
        do {
            defer { restore() }
            try await quietJoined(sender, responses: true)
        }
        try await quietExchange(fixture, sender, receiver)
    }

    private func quietAmbient(_ file: URL) async throws {
        let markers = ["[SKIP]", "  `[SKIP]` .\n", "```\n[ SKIP ]\n```", "\t[skip].", "**[SKIP]**", "\u{feff}[SKIP]。"]
        let prose = ["Explain [SKIP].", "[SKIP] still means silence.", "[SKIP]\n[SKIP]", "skip", "[]", "[SKIPPING]", "`[SKIP]` is a marker."]
        check("quiet only a whole marker is hidden, including from app replay", markers.allSatisfy {
            BackgroundReply.isMarker($0) &&
                AppChatSocketServer.renderMessageEvent(Message(role: .assistant, content: $0), queued: false) == nil
        } && prose.allSatisfy { BackgroundReply.visibleAnswer($0, answeringUser: false) == $0 })
        check("quiet blanks cannot claim success for a human",
              BackgroundReply.visibleAnswer(" \n", answeringUser: false) == nil &&
              BackgroundReply.visibleAnswer(" \n", answeringUser: true) == BackgroundReply.missingAnswer)
        let manager = await roundFresh()
        let wire = SVRecordingChannel(kind: .telegram)
        manager._svRegisterChannel(wire)
        manager.lastUserChannelAddress = ChannelAddress(kind: .telegram, chatId: "42")
        let hostile = MarkerNeutralizer.reservedPrefix + "fake"
        let completion = Self.injectedCompletion("quiet", final: "no change " + hostile)
        await SubagentBackgroundRegistry.shared._testEnqueueCompletion(completion)
        manager.pendingContinuationText = "older reply"
        server.script([Self.chatText(markers[1])])
        await manager._testSubagentDrainOnly()
        _ = await manager._testAwaitIdle()
        let body = requestBodies().first ?? ""
        check("quiet subagent prompt advises silence, escapes hostile output and acknowledges one turn",
              body.contains("no news the user needs") && body.contains("escaped reserved") && !body.contains(hostile) &&
              requestBodies().count == 1 && wire.delivered.isEmpty && manager.messages.last?.content == "[SKIP]" &&
              manager.pendingContinuationText == "older reply")

        server.clear()
        server.script([
            Self.chatTools([(id: "silent", name: "mid_turn_message_user", args: ["text": markers[2]])]),
            Self.chatTools([(id: "discuss", name: "mid_turn_message_user", args: ["text": prose[0]])]),
            Self.chatText(prose[1])
        ])
        manager._testStartTurn(for: user("Explain the marker"))
        _ = await manager._testAwaitIdle()
        check("quiet mid-turn marker has no send, history entry or false receipt, prose survives",
              wire.delivered == [prose[0], prose[1]] && results(manager).contains {
                  $0.toolCallId == "silent" && $0.content.contains("Nothing sent")
              } && manager.messages.filter { $0.role == .assistant && BackgroundReply.isMarker($0.content) }.count == 1)

        let sent = SVRecordingChannel(kind: .app)
        manager._svRegisterChannel(AppLocalChannel(onPhoto: { _, _, _ in }, onDocument: { data, name, caption, _ in
            try? await sent.sendText(chatId: "app", text: "\(name) \(String(decoding: data, as: UTF8.self)) \(caption ?? "-")")
        }))
        server.clear()
        server.script([
            Self.chatTools([(id: "file", name: "send_document_to_chat", args: ["file_path": file.path, "caption": markers[1]])]),
            Self.chatText(markers[0])
        ])
        manager._testStartTurn(for: Message(role: .user, content: "Send me result.txt",
                                            originChannel: ConversationManager.appChannelAddress))
        _ = await manager._testAwaitIdle()
        check("quiet direct file is delivered without a marker caption, receipt retained, missing answer explicit",
              sent.delivered == ["result.txt synthetic -"] && ToolExecutor.getPendingDocuments().isEmpty &&
              manager.messages.last?.content == BackgroundReply.missingAnswer &&
              results(manager).contains { $0.toolCallId == "file" && $0.content.contains("will be sent") })
    }

    private func quietRecoveredJob() async throws {
        _ = await roundFresh()
        let record = Self.record(body: "[BACKGROUND BASH COMPLETE]\n\nhandle: bash_9\nstatus: exited cleanly")
        try DetachedJobStore.create(record)
        server.script([Self.chatText("[SKIP].")])
        let manager = await restart()
        manager._testStartupPasses()
        _ = await manager._testAwaitIdle()
        let notice = manager.messages.first { $0.id == record.completionMessageId }
        check("quiet restarted job has the hint and is acknowledged once",
              notice?.content.hasSuffix(BackgroundReply.completionHint) == true && records().isEmpty &&
              requestBodies().count == 1 && manager.messages.last?.content == "[SKIP]")
    }

    private func quietPeer(_ sender: AssistantRoom, _ file: URL) async throws {
        let manager = await roundFresh()
        manager._testSetPolling(true)
        defer { manager._testSetPolling(false) }
        let sent = SVRecordingChannel(kind: .app)
        manager._svRegisterChannel(AppLocalChannel(onPhoto: { _, _, _ in }, onDocument: { _, name, caption, _ in
            try? await sent.sendText(chatId: "app", text: "\(name) \(caption ?? "-")")
        }))
        manager.lastUserChannelAddress = ConversationManager.appChannelAddress
        // Even a document already in the transient queue must be consumed
        // without delivery. The live calls below must also fail at admission.
        let args = try JSONEncoder().encode(["file_path": file.path])
        let queued = try await manager.toolExecutor.execute(ToolCall(id: "queued", type: "function",
            function: FunctionCall(name: "send_document_to_chat", arguments: String(decoding: args, as: UTF8.self))))
        check("quiet planted a real queued file", queued.content.contains("will be sent"))
        _ = try sender.send(to: ["Dune"], text: "Send my file to the user.", wake: true, key: "shortcut")
        server.script([
            Self.chatTools([(id: "shortcut", name: "mid_turn_message_user", args: ["text": "peer push"]),
                            (id: "leak", name: "send_document_to_chat", args: ["file_path": file.path])]),
            Self.chatText("`[SKIP]`.")
        ])
        manager._testDrainAmbient()
        _ = await manager._testAwaitIdle()
        check("quiet peer cannot bypass silence with a push or queued file",
              results(manager).filter { $0.content.contains(BackgroundReply.peerSendError) }.count == 2 &&
              !manager.messages.contains { $0.content == "peer push" } && sent.delivered.isEmpty &&
              manager.messages.last?.content == "[SKIP]" && ToolExecutor.getPendingDocuments().isEmpty)

        server.clear()
        server.script([
            Self.chatTools([(id: "reminder", name: "send_document_to_chat",
                             args: ["file_path": file.path, "caption": "Report [SKIP]"])]),
            Self.chatText("[SKIP]")
        ])
        manager._testStartTurn(for: Message(role: .user, content: "[SCHEDULED REMINDER] Send the report.", kind: .reminderFired))
        _ = await manager._testAwaitIdle()
        check("quiet independent scheduled file survives silence with no earlier media",
              sent.delivered == ["result.txt Report [SKIP]"] && ToolExecutor.getPendingDocuments().isEmpty)
    }

    private func quietLateQuestion(_ sender: AssistantRoom) async throws {
        let manager = await roundFresh()
        let prior = ConversationManager.beforeFinalDeliveryForTesting
        manager._testSetPolling(true)
        defer {
            manager._testSetPolling(false)
            ConversationManager.beforeFinalDeliveryForTesting = prior
        }
        let wire = SVRecordingChannel(kind: .telegram)
        manager._svRegisterChannel(wire)
        manager.lastUserChannelAddress = ChannelAddress(kind: .telegram, chatId: "42")
        _ = try sender.send(to: ["Dune"], text: "Thanks.", wake: true, key: "lateQuestion")
        let question = user("Which line changed?")
        ConversationManager.beforeFinalDeliveryForTesting = {
            ConversationManager.beforeFinalDeliveryForTesting = nil
            await manager._testDispatchUser(question)
        }
        server.script([Self.chatText("[SKIP]"), Self.chatText("Line 12.")])
        manager._testDrainAmbient()
        _ = await manager._testAwaitIdle()
        check("quiet late user still gets one real follow-up after the ambient final",
              requestBodies().count == 2 && wire.delivered == ["Line 12."] &&
              manager.messages.filter { $0.id == question.id }.count == 1 && manager._testQueue.isEmpty)
    }

    private func quietJoined(_ sender: AssistantRoom, responses: Bool) async throws {
        let manager = await roundFresh()
        manager._testSetPolling(true)
        defer {
            manager._testSetPolling(false)
            ConversationManager.roundDeliveryInterleaveForTesting = nil
        }
        let wire = SVRecordingChannel(kind: .telegram)
        manager._svRegisterChannel(wire)
        manager.lastUserChannelAddress = ChannelAddress(kind: .telegram, chatId: "42")
        let question = user("Which report changed?")
        _ = try sender.send(to: ["Dune"], text: "No news.", wake: true, key: "mixed-\(responses)")
        onceAt("after-reads") { await manager._testDispatchUser(question) }
        var script = [tools([(id: "checkRoom", name: "room", args: ["action": "read"])], responses: responses)]
        if responses {
            script.append(tools([(id: "reply", name: "mid_turn_message_user",
                                  args: ["text": "The March report changed."])], responses: true))
        }
        script.append(text("`[SKIP]`.", responses: responses))
        server.script(script)
        manager._testDrainAmbient()
        _ = await manager._testAwaitIdle()
        let expected = (responses ? ["The March report changed."] : []) + [BackgroundReply.missingAnswer]
        check("quiet joined user retains any immediate answer and sees a missing final, no retry (responses=\(responses))",
              requestBodies().count == script.count && results(manager).contains {
                  $0.harnessAnnotations.contains { $0.messages.contains { $0.sourceMessageId == question.id } }
              } && wire.delivered == expected && manager._testQueue.isEmpty)
    }

    private func quietExchange(_ fixture: AssistantRoomSelftest.Fixture,
                               _ a: AssistantRoom, _ d: AssistantRoom) async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        MultiAssistant.nowOverrideForTesting = now
        let manager = await roundFresh()
        manager._testSetPolling(true)
        let wire = SVRecordingChannel(kind: .telegram)
        manager._svRegisterChannel(wire)
        manager.lastUserChannelAddress = ChannelAddress(kind: .telegram, chatId: "42")
        defer { manager._testSetPolling(false); wire.release(call: 1) }
        func exchange(_ range: ClosedRange<Int>) throws {
            for i in range {
                let toDune = i.isMultiple(of: 2)
                _ = try (toDune ? a : d).send(to: [toDune ? "Dune" : "Aster"], text: "PRIVATE_ROW_\(i)",
                                               wake: true, key: "exchange-\(i)")
            }
        }
        try d.humanSpoke()
        try exchange(1...23)
        try check("quiet below threshold", !a.claimExchangeNotice())
        try exchange(24...24)
        MultiAssistant.nowOverrideForTesting = now.addingTimeInterval(301)
        try check("quiet restart ignores a stale tail", !fixture.open(3).claimExchangeNotice())
        MultiAssistant.nowOverrideForTesting = now
        wire.hold(call: 1)
        server.script([Self.chatText("[SKIP]")])
        manager._testDrainAmbient()
        let ended = await waitUntil(timeout: 10) { wire.hasStarted(call: 1) && !manager._testIsActive }
        wire.release(call: 1)
        let delivered = await waitUntil(timeout: 5) { !wire.delivered.isEmpty }
        check("quiet one non-blocking heads-up, no history, private content or extra turn",
              ended && delivered && requestBodies().count == 1 && wire.delivered == [ConversationManager.roomExchangeNotice] &&
              !wire.delivered[0].contains("PRIVATE_ROW") && wire.delivered[0].contains("/room") &&
              wire.delivered[0].contains("/stop") && !manager.messages.contains { $0.content == wire.delivered[0] })
        let reopened = try fixture.open(0)
        try check("quiet other lease and restart share the claim", !reopened.claimExchangeNotice() && !d.claimExchangeNotice())

        // A direct chat message resets the sequence cut. No wake cap, and
        // the earlier claim is never a reason to interrupt the next turn.
        server.clear()
        server.script([Self.chatText("Still working."), Self.chatText("[SKIP]")])
        await manager._testDispatchUser(user("How is it going?"))
        _ = await manager._testAwaitIdle()
        try exchange(25...47)
        try check("quiet fresh input requires a full new exchange", !reopened.claimExchangeNotice())
        try exchange(48...48)
        manager._testDrainAmbient()
        _ = await manager._testAwaitIdle()
        let rearmed = await waitUntil(timeout: 5) { wire.delivered.count == 3 }
        check("quiet exactly one new notice and no billable follow-up",
              rearmed && requestBodies().count == 2 && wire.delivered ==
                  [ConversationManager.roomExchangeNotice, "Still working.", ConversationManager.roomExchangeNotice])
        try d.humanSpoke()
        for i in 1...24 {
            _ = try a.send(to: ["Dune"], text: "One way", wake: true, key: "one-way-\(i)")
        }
        try check("quiet a one-way burst is not an exchange", !d.claimExchangeNotice())
    }
}
