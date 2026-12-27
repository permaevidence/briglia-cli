import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor TestVoiceProvider {
    let calls: URL
    let point: String
    let hold: TransportFlag

    init(_ calls: URL, point: String, hold: TransportFlag) {
        self.calls = calls
        self.point = point
        self.hold = hold
    }

    func answer(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var count = (try? Data(contentsOf: calls)) ?? Data()
        count.append(1)
        try count.write(to: calls, options: .atomic)
        let deadline = Date().addingTimeInterval(10)
        while hold.isOn && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        if point == "audio-before" { throw URLError(.cannotConnectToHost) }
        if point == "audio-after" { throw URLError(.timedOut) }
        let text = point == "audio-empty" ? "  " : "test recording"
        let denied = point == "audio-denied"
        let data = try JSONSerialization.data(withJSONObject: denied ? ["error": ["message": "no credit"]] : ["text": text])
        return (data, HTTPURLResponse(url: request.url!, statusCode: denied ? 402 : 200, httpVersion: nil, headerFields: nil)!)
    }
}

extension SubmitTest {
    // The old socket writer does not sort object keys. Check the actual
    // bytes of this flat acknowledgement, allowing only for key order.
    private func legacyVoiceReply(_ path: String) async -> Bool {
        await Task.detached {
            guard var client = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) else { return false }
            defer { client.closeConnection() }
            guard client.readEvent(ofType: "hello") != nil else { return false }
            client.sendLine(["type": "voice", "ref": "old", "path": path])
            let expected = [#""type":"ack""#, #""ref":"old""#, #""transcription":"test recording""#,
                            #""queued_mid_turn":true"#].sorted()
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                while let end = client.buffer.firstIndex(of: 10) {
                    let line = String(decoding: client.buffer[..<end], as: UTF8.self)
                    client.buffer.removeSubrange(...end)
                    if line.hasPrefix("{"), line.hasSuffix("}"),
                       line.dropFirst().dropLast().components(separatedBy: ",").sorted() == expected { return true }
                }
                var item = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
                guard poll(&item, 1, 10000) > 0 else { return false }
                var bytes = [UInt8](repeating: 0, count: 8192)
                let n = recv(client.fd, &bytes, bytes.count, 0)
                guard n > 0 else { return false }
                client.buffer.append(contentsOf: bytes.prefix(n))
            }
            return false
        }.value
    }

    func audio(_ point: String, phase: String, h: MidturnHarness) async throws {
        let audio = home.appendingPathComponent("note.m4a")
        let sidecar = home.appendingPathComponent("note.transcript.json")
        let calls = home.appendingPathComponent("calls.bin")
        func count() -> Int { (try? Data(contentsOf: calls).count) ?? 0 }
        let hold = TransportFlag(), returned = TransportFlag(), replied = TransportFlag()
        let provider = TestVoiceProvider(calls, point: point, hold: hold)
        let replacing = point == "audio-replace" || point == "audio-abort"
        if !replacing && point != "audio-join" && point != "audio-closing" { hold.turnOff() }
        OpenAITranscriptionService.overrideForTesting = OpenAITranscriptionService(transport: { request in
            try await provider.answer(request)
        })
        defer {
            hold.turnOff()
            AppChatSocketServer.submitCheckpointForTesting = nil
            OpenAITranscriptionService.overrideForTesting = nil
        }
        if point != "audio-provider" {
            try KeychainHelper.save(key: KeychainHelper.openAITranscriptionApiKeyKey, value: "synthetic-voice")
        }
        let bytes = Data("recording".utf8)
        if phase != "restart" { try bytes.write(to: audio) }
        var request = try self.request()
        request["type"] = "transcribe"
        request["text"] = nil
        request["path"] = audio.path
        let expected = try JSONDecoder().decode(AppChatTranscribe.self, from: AppChatWire.encode(request))
        func verifyFile() throws {
            let saved = try JSONDecoder().decode(AppChatTranscribe.Saved.self, from: Data(contentsOf: sidecar))
            let attrs = try FileManager.default.attributesOfItem(atPath: sidecar.path)
            try check(saved.id == id && saved.epoch == expected.epoch && saved.target == expected.target &&
                      saved.text == "test recording" && (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                      "wrong transcript or permissions")
        }
        func transcript(_ client: Peer, ref: String = "first") async throws {
            let event = try await client.read("transcript", ref: ref)
            try check(event["text"] as? String == "test recording" && event["id"] as? String == id.uuidString,
                      "wrong transcript reply")
            try verifyFile()
        }
        func refused(_ request: Event, _ code: String, charged: Bool, calls wanted: Int) async throws {
            peer.send(request)
            let event = try await peer.read("nack", ref: "first")
            try check(event["outcome"] as? String == "refused" && event["code"] as? String == code &&
                      event["retry"] as? Bool == false && event["charged"] as? Bool == charged &&
                      event["id"] as? String == id.uuidString && count() == wanted, "wrong refusal or call count: \(event)")
        }

        AppChatSocketServer.submitCheckpointForTesting = { step in
            if step == "transcript-joined" { hold.turnOff() }
            if step == "transcript-returned" { returned.turnOff() }
            if step == "transcript-replied" { replied.turnOff() }
            if phase == "seed", step == "transcript-" + String(point.dropFirst(6)) { Self.die() }
        }
        if phase == "restart" {
            try check(count() == 1, "provider repeated during startup")
            if point == "audio-returned" {
                try check(!FileManager.default.fileExists(atPath: sidecar.path), "partial transcript survived")
                // A new explicit request is the only permission to retry.
            } else { try verifyFile() }
            peer.send(request)
            try await transcript(peer)
            try check(count() == (point == "audio-returned" ? 2 : 1), "wrong number of calls after restart")
            return
        }
        switch point {
        case "audio-provider": try await refused(request, "provider", charged: false, calls: 0)
        case "audio-before", "audio-denied", "audio-after":
            try await refused(request, "failed", charged: point == "audio-after", calls: 1)
        case "audio-closing":
            peer.send(request)
            try check(await h.waitUntil { count() == 1 }, "provider not reached")
            manager.admissionPaused = true
            defer { manager.admissionPaused = false }
            hold.turnOff()
            try await transcript(peer)
            // A new recording waits until the assistant takes messages again.
            try FileManager.default.removeItem(at: sidecar)
            try await refused(request, "unsettled", charged: false, calls: 1)
        case "audio-empty": try await refused(request, "empty", charged: true, calls: 1)
        case "audio-file":
            var bad = request
            bad["path"] = "relative"
            try await refused(bad, "malformed", charged: false, calls: 0)
            try Data().write(to: audio)
            try await refused(request, "file", charged: false, calls: 0)
            let handle = try FileHandle(forWritingTo: audio)
            try handle.truncate(atOffset: UInt64(AppChatSocketServer.maxVoiceBytes + 1))
            try handle.close()
            try await refused(request, "file", charged: false, calls: 0)
            try FileManager.default.removeItem(at: audio)
            try await refused(request, "file", charged: false, calls: 0)
            return
        case "audio-disk":
            try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: false)
            try await refused(request, "disk", charged: true, calls: 1)
        case "audio-legacy":
            manager._testSetActiveRunPlaceholder(true)
            try check(await legacyVoiceReply(audio.path) && count() == 1 &&
                      !FileManager.default.fileExists(atPath: sidecar.path), "legacy voice changed")
        case "audio-join":
            let second = try await Peer.open()
            peer.send(request)
            try check(await h.waitUntil { count() == 1 }, "provider not reached")
            var again = request
            again["ref"] = "second"
            second.send(again)
            try await transcript(peer)
            try await transcript(second, ref: "second")
            peer.send(request)
            try await transcript(peer)
            try check(count() == 1, "joined or cached request repeated")
        case "audio-abort", "audio-replace":
            peer.send(request)
            try check(await h.waitUntil { count() == 1 }, "provider not reached")
            manager.replacingChatHistory = true
            let previous = try ReplacementEpoch.read()
            try ChatEpochs.advance(.preparingImport)
            hold.turnOff()
            try check(await h.waitUntil { !returned.isOn }, "provider did not return")
            try check(replied.isOn && !FileManager.default.fileExists(atPath: sidecar.path), "published during replacement")
            if point == "audio-abort" { ChatEpochs.aborted(from: previous) }
            else { try ChatEpochs.committed() }
            manager.replacingChatHistory = false
            try await peer.reset()
            try check(await h.waitUntil { !replied.isOn }, "transcription remained parked")
            let next = try await Peer.open()
            next.send(request)
            if point == "audio-abort" {
                try await transcript(next)
            } else {
                let event = try await next.read("nack", ref: "first")
                try check(event["code"] as? String == "replaced" && !FileManager.default.fileExists(atPath: sidecar.path),
                          "late transcript crossed replacement")
            }
            try check(count() == 1, "replacement repeated transcription")
        case "audio-submit":
            peer.send(request)
            try await transcript(peer)
            var submit = try self.request()
            submit["text"] = "test recording"
            submit["voice"] = true
            ConversationManager.activeTurnMarkerWriteFaultForTesting = { true }
            try await peer.expect(submit, "refused", code: "disk")
            ConversationManager.activeTurnMarkerWriteFaultForTesting = nil
            peer.send(request)
            try await transcript(peer)
            manager._testSetActiveRunPlaceholder(true)
            try await peer.expect(submit, "queued")
            try check(count() == 1 && manager.pendingMidTurnMessages.first?.submission == .voice, "failed submit lost voice")
        case "audio-lost":
            let lost = try await Peer.open()
            lost.send(request)
            try check(await h.waitUntil { !replied.isOn }, "no reply")
            try verifyFile()
            Self.die()
        default:
            peer.send(request)
            try await transcript(peer)
            throw ValidationError("missed transcript kill point")
        }
        try check(try Data(contentsOf: audio) == bytes, "recording changed")
    }
}
