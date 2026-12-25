#if os(macOS)
import Foundation

extension HostContractSocket {
    /// Reuse the already authenticated parent in its disposable lab. Use a
    /// separate installation with no primary, no provider and no enabled
    /// worker. The fixture supplies both intent records as the starter.
    static func signedRunner() throws {
        let binary = UpgradeService.executableURL
        let lab = binary.deletingLastPathComponent()
        guard lab.lastPathComponent.hasPrefix("bhc-peer-"),
              StoragePaths.dataRoot.resolvingSymlinksInPath().path == lab.appendingPathComponent("d/briglia").path
        else { throw ExtrasRunner.Failure.invalid }
        let base = lab.appendingPathComponent(UUID().uuidString)
        let halt = base.appendingPathComponent("halt")
        var environment = HostContractLab.cleanEnvironment(root: base.path)
        environment["BRIGLIA_TEST_SUPERVISOR_STOP_FILE"] = halt.path
        let data = base.appendingPathComponent("d/briglia")
        let host = data.appendingPathComponent("host")
        let paths = AssistantRegistry.Paths(root: MachinePaths.sharedRoot(environment))
        try PrivateStorage.ensureDirectory(host)
        try PrivateStorage.ensureDirectory(paths.root)
        try Data().write(to: host.appendingPathComponent("intent.lock"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: host.appendingPathComponent("intent.lock").path)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        var work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        work.autostart = false
        let doc = AssistantRegistry.Document(version: 1, records: [main, work])
        try AssistantRegistry.write(doc, paths)
        let owner = HostContext.newInstanceID()
        let other = HostContext.newInstanceID()
        let intent = host.appendingPathComponent("intent.json")
        func writeFixture(_ desired: String, _ counter: Int) throws -> Data {
            let bytes = try JSONEncoder().encode(HostIntent.Record(desired: desired, counter: counter, writer: "starter", at: 1))
            try bytes.write(to: intent, options: .atomic)
            return bytes
        }
        func request(_ action: String, counter: Int = 1, instance: String? = nil, foreign: Bool = false,
                     path: String? = nil, id: String = HostContext.newInstanceID()) throws -> [String: Any] {
            var object: [String: Any] = ["v": 1, "action": action, "counter": counter, "owner": foreign ? other : owner,
                                         "request_id": id, "main_generation": main.generation, "data_root": path ?? data.path]
            object["instance"] = instance
            let bytes = try JSONSerialization.data(withJSONObject: object)
            let result = HostContractLab.run([binary.path, "setup-api", "extras-runner"], environment: environment,
                                             input: String(decoding: bytes, as: UTF8.self))
            guard result.status == 0, !result.output.contains(owner), !result.output.contains(other),
                  let reply = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any],
                  reply["request_id"] as? String == id, reply["v"] as? Int == 1
            else { throw ExtrasRunner.Failure.invalid }
            return reply
        }
        defer {
            try? Data().write(to: halt)
            _ = HostContractLab.waitUntil(5) { !AssistantControl.supervisorRunning(paths) }
        }
        let on = try writeFixture(HostIntent.running, 1)
        guard try request("status")["state"] as? String == "absent",
              try request("start", path: data.path + "/..")["code"] as? String == "stale",
              try request("start", counter: 2)["code"] as? String == "stale",
              !AssistantControl.supervisorRunning(paths) else { throw ExtrasRunner.Failure.stale }
        let start = HostContext.newInstanceID()
        let running = try request("start", id: start)
        guard let instance = running["instance"] as? String, running["state"] as? String == "running",
              (running["children"] as? [[String: Any]])?.first?["state"] as? String == "disabled",
              try request("start", id: start)["instance"] as? String == instance,
              try request("status", instance: instance)["instance"] as? String == instance,
              try request("stop", instance: instance)["code"] as? String == "stale",
              try Data(contentsOf: intent) == on else { throw ExtrasRunner.Failure.unavailable }
        let foreign = try request("status", foreign: true)
        guard foreign["state"] as? String == "foreign", foreign["instance"] == nil else { throw ExtrasRunner.Failure.stale }
        let off = try writeFixture(HostIntent.stopped, 2)
        let stop = HostContext.newInstanceID()
        guard try request("start")["code"] as? String == "stale",
              try request("stop", counter: 2, instance: HostContext.newInstanceID())["code"] as? String == "stale",
              try request("stop", counter: 2, instance: instance, id: stop)["state"] as? String == "stopped",
              try request("stop", counter: 2, instance: instance, id: stop)["state"] as? String == "stopped",
              try request("status", counter: 2)["state"] as? String == "absent",
              !AssistantControl.supervisorRunning(paths), try AssistantRegistry.read(paths) == doc,
              try Data(contentsOf: intent) == off else { throw ExtrasRunner.Failure.incomplete }
    }
}
#endif
