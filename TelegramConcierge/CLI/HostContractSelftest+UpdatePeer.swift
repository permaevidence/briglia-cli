import Foundation

extension HostContractSocket {
    @MainActor static func checkUpdateFraming(_ log: HostCheckLog, id: String, generation: Int, now: Int) async {
        // HostContractLab.request adds a ref. These frames intentionally
        // bypass that convenience, but still use the real accepted socket.
        for verb in ["host_updates_report", "upgrade_request", "upgrade_cancel", "upgrade_permit", "upgrade_get", "upgrade_authorize"] {
            for malformed in [false, true] {
                let rejected = await Task.detached {
                    guard var client = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) else { return false }
                    defer { client.closeConnection() }
                    var body: [String: Any] = ["type": verb, "generation": generation, "id": id,
                                               "origin": "terminal", "token": NSNull()]
                    if malformed { body["ref"] = 5 }
                    client.sendLine(body)
                    let reply = client.readEvent(ofType: verb + "_result")
                    return reply?["ok"] as? Bool == false && reply?["refused"] as? String == "request_unreadable"
                }.value
                log.check("framing \(verb) rejects \(malformed ? "numeric" : "missing") ref before auth or mutation",
                          rejected && UpgradeIntentStore.live.read(now: now).value?.find(id) == nil)
            }
        }
        let missing = await ask(["type": "upgrade_request", "origin": "terminal", "generation": generation,
                                 "id": id, "offer_id": NSNull()], reply: "upgrade_request_result")
        log.check("terminal selection token must be present", missing?["refused"] as? String == "invalid_token")
    }

    #if os(macOS)
    static func checkSignedParent(_ log: HostCheckLog) {
        let root = URL(fileURLWithPath: "/tmp/bhc-peer-" + UUID().uuidString.prefix(8))
        let parent = root.appendingPathComponent("briglia")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            // Never sign a hard link to the build. The fixture uses
            // codesign --sign - and the existing development requirement.
            let source = UpgradeService.executableURL
            try FileManager.default.copyItem(at: source, to: parent)
            SelftestBundle.linkBeside(parent, source: source)
            try MacAppsFixture.sign(parent, identifier: "com.permaevidence.briglia.mac." + "test.host")
            var environment = HostContractLab.cleanEnvironment(root: root.path)
            environment["CFFIXED_USER_HOME"] = root.path
            let result = HostContractLab.run([parent.path, "__host-contract-selftest", "--role", "update-parent"],
                                             environment: environment, timeout: 110)
            log.check("signed starter authenticates over a live parent socket",
                      result.status == 0 && result.output.contains("managed child verified"), result.output)
        } catch { log.check("signed starter fixture", false, "\(error)") }
    }

    static func signedParent() -> Bool {
        let root = UpgradeService.executableURL.deletingLastPathComponent()
        guard root.lastPathComponent.hasPrefix("bhc-peer-"),
              StoragePaths.dataRoot.resolvingSymlinksInPath().path == root.appendingPathComponent("d/briglia").path else { return false }
        let child = HostContractDaemon.start([HostContext.featuresKey: "unified_updates"], hosted: HostContext.newInstanceID())
        defer { child.kill9() }
        guard var status = HostContractDaemon.ready(child, 60) else { return false }
        let ready = HostContractLab.waitUntil(20) {
            if (status["updates"] as? [String: Any])?["generation"] is Int { return true }
            if let next = HostContractDaemon.status(2), next["pid"] as? Int == Int(child.pid) { status = next }
            return false
        }
        guard ready, let instance = status["instance_id"] as? String,
              let image = status["image"] as? Int, let updates = status["updates"] as? [String: Any],
              let generation = updates["generation"] as? Int, updates["managed"] as? Bool == false else { return false }
        let app: [String: Any] = ["version": "1", "sequence": 1, "offer": NSNull(), "check": "none", "checked_at": NSNull()]
        let report: [String: Any] = ["type": "host_updates_report", "generation": generation, "updater": "ok",
            "adoption_id": HostContext.newInstanceID(),
            "launch": ["instance_id": instance, "image": image] as [String: Any],
            "host_api_max": 1, "app": app, "steps": [], "notices_acked": []]
        guard HostContractLab.request(report, reply: "host_updates_report_result")?["ok"] as? Bool == true,
              let next = HostContractDaemon.status()?["updates"] as? [String: Any],
              next["managed"] as? Bool == true else { return false }
        print("managed child verified")
        return true
    }
    #endif
}
