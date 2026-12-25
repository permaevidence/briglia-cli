import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
import Security
#endif

extension ExtrasRunner {
    static func addFacts(to facts: inout [String: Any], presence: HostStored<Bool>, paths: AssistantRegistry.Paths,
                         others: (Endpoint) -> Bool? = ExtrasRunner.others) {
        facts["runner_api"] = 1
        switch presence {
        case .value(false): facts["has_extras"] = false
        case .value(true):
            guard let dir = try? directory(paths), let doc = try? checkedRegistry(dir),
                  let main = doc.record(AssistantProfile.defaultName) else { return }
            facts["main_generation"] = main.generation
            if let runner = own(in: dir, main: main.generation) {
                facts["own_runner"] = true
                // Mac app 0.1.5 takes any supervisor for one that runs the
                // first assistant too. It then has no On and Off for it, and
                // doesn't start it again after a crash. Ours never runs that
                // one. Asked to make way, it still counts: a `daemon --all`
                // may be next, and that one does.
                if facts["supervisor"] as? Bool == true, others(runner) == false,
                   Leave.read(for: runner, in: dir) == nil { facts["supervisor"] = false }
            }
            if doc.records.allSatisfy({ $0.state == "active" }) {
                facts["has_extras"] = doc.records.count > 1
                // Discovery advertises the API even on an unhosted CLI.
                // Only the live hosted daemon can attest its own launch.
                if let (state, hosted) = HostContext.directoryLaunch, hosted, HostPeer.liveRunnerHost(state),
                   InstanceLease.verifiedLocalOwner,
                   let member = MemberEntry.current, member.sidecar.role == "assistant",
                   member.sidecar.sessionKind == "daemon", member.verifiesCurrentProcess(),
                   let hash = ResponderIdentity.compute() {
                    facts["runner_launch"] = ["incarnation": member.sidecar.incarnation, "cdhash": hash]
                }
            }
        default: break
        }
    }

    static func checkedRegistry(_ dir: HostDir) throws -> AssistantRegistry.Document {
        guard let data = dir.read("registry.json").value, let string = String(data: data, encoding: .utf8),
              (try? StrictJSON.parse(string)) != nil,
              let doc = try? JSONDecoder().decode(AssistantRegistry.Document.self, from: data),
              valid(doc), Set(doc.records.map { $0.generation.lowercased() }).count == doc.records.count,
              dir.stillNamed() else { throw Failure.unavailable }
        return doc
    }

    /// The starter chooses a capability. Installation and lock identities
    /// come exclusively from the open installation, including before the
    /// primary has started. Carry them through detached exec and worker entry.
    struct Binding: Codable, Equatable {
        let root: HostDir.FileIdentity
        let host: HostDir.FileIdentity
        let shared: HostDir.FileIdentity
        let intentLock: HostDir.FileIdentity
        let generation: String
        var counter: Int

        var scope: String {
            [root, host, shared, intentLock].map { "\($0.device):\($0.inode)/" }.joined()
        }

        static func identity(_ fd: Int32) throws -> HostDir.FileIdentity {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
            else { throw Failure.unavailable }
            return .init(info)
        }

        static func capture(generation: String, counter: Int, base: UpgradeIntentStore = .live,
                            paths: AssistantRegistry.Paths = .live) throws -> Binding {
            let host = try UpgradeFiles.folder(base.root.appendingPathComponent("host"), create: false)
            let shared = try directory(paths)
            var root = stat(), lock = stat()
            guard base.sameDataRoot, lstat(base.root.path, &root) == 0, root.st_uid == geteuid(),
                  root.st_mode & 0o022 == 0,
                  fstatat(host.descriptor, "intent.lock", &lock, AT_SYMLINK_NOFOLLOW) == 0,
                  lock.st_mode & S_IFMT == S_IFREG, lock.st_nlink == 1, lock.st_uid == geteuid(),
                  lock.st_mode & 0o077 == 0, host.stillNamed(), shared.stillNamed() else { throw Failure.unavailable }
            return try Binding(root: .init(root), host: identity(host.descriptor), shared: identity(shared.descriptor),
                               intentLock: .init(lock), generation: generation, counter: counter)
        }

        func admit(running: Bool?, counter: Int? = nil, forSpawn: Bool = false) throws -> Admission {
            var current = self
            if let counter { current.counter = counter }
            return try Admission(current, running: running, forSpawn: forSpawn)
        }

        /// A late final leader or a delayed cooperative quit sees default's
        /// intent, never the extra's own host folder. Atomic reads here do
        /// not invert the runner's intent -> registry -> worker lock order.
        func allowsWorker(running: Bool, stoppedAt: Int? = nil, reexec: Bool = false) -> Bool {
            let base = UpgradeIntentStore.live.root
            guard let dir = try? UpgradeFiles.folder(base.appendingPathComponent("host"), create: false),
                  (try? Self.identity(dir.descriptor)) == host,
                  let record = Admission.record(dir.read("intent.json")),
                  // An assistant that outlived an Off goes on under the next On.
                  let expected = (running ? max(counter, record.counter) : stoppedAt),
                  Admission.matches(record, counter: expected, running: running),
                  (try? Self.capture(generation: generation, counter: counter)) == self,
                  dir.stillNamed() else { return false }
            // A re-executing participant must reach MemberEntry to ack a
            // committed upgrade. It cannot bypass the startup barrier.
            return (running && reexec) || UpgradeBarrier.current()?.isActive != true
        }
    }

    /// Short, nonblocking admission. No socket exchange, reply polling,
    /// process wait or upgrade probe child under intent.lock/registry.lock.
    /// The adapter and the actual executor each take their own fresh view.
    final class Admission {
        let binding: Binding
        let running: Bool?
        let upgrade: FirstAddAdmission
        let workerImage: ExtrasBoot.WorkerImage?
        let host: HostDir
        let intent: ProfileFileLock
        let shared: HostDir
        let registryLock: ProfileFileLock
        let doc: AssistantRegistry.Document

        /// Only an ordinary starter's status observation can share the host
        /// intent lock. The legacy signed peer retains exclusive admission.
        struct StatusRead {
            let binding: Binding

            init?(_ input: ExtrasAPI.Input, binding: Binding, parent: HostPeer.Parent,
                  environment: [String: String]) {
                guard input.action == .status, input.main == binding.generation, input.counter == binding.counter,
                      HostPeer.runnerContract(environment, parent: parent, signedDevelopmentParent: { false })
                else { return nil }
                self.binding = binding
            }

            func admit() throws -> Admission {
                try Admission(binding, running: nil, forSpawn: false, status: self)
            }
        }

        convenience init(_ binding: Binding, running: Bool?, forSpawn: Bool) throws {
            try self.init(binding, running: running, forSpawn: forSpawn, status: nil)
        }

        private init(_ binding: Binding, running: Bool?, forSpawn: Bool, status: StatusRead?) throws {
            self.binding = binding
            self.running = running
            upgrade = try FirstAddAdmission()
            workerImage = forSpawn ? (try ExtrasBoot.WorkerImage()) : nil
            host = try UpgradeFiles.folder(UpgradeIntentStore.live.root.appendingPathComponent("host"), create: false)
            shared = try directory(.live)
            intent = try Self.lockIntent(in: host, status: status)
            registryLock = try Self.lockRegistry(in: shared)
            doc = try checkedRegistry(shared)
            try verify()
        }

        static func lockIntent(in host: HostDir, status: StatusRead?) throws -> ProfileFileLock {
            guard status != nil else { return try lock("intent.lock", in: host, create: false) }
            return try acquired(UpgradeFiles.take(URL(fileURLWithPath: "/intent.lock"), in: host,
                                                  waitSeconds: 0, create: false, shared: true))
        }

        /// An admission only reads the registry. Sharing its lock still
        /// keeps every writer out until the admission ends.
        static func lockRegistry(in shared: HostDir) throws -> ProfileFileLock {
            try acquired(UpgradeFiles.take(URL(fileURLWithPath: "/registry.lock"), in: shared,
                                           waitSeconds: 0, create: true, shared: true))
        }

        static func lock(_ name: String, in dir: HostDir, create: Bool) throws -> ProfileFileLock {
            let url = URL(fileURLWithPath: "/").appendingPathComponent(name)
            return try acquired(UpgradeFiles.take(url, in: dir, waitSeconds: 0, create: create, shared: false))
        }

        private static func acquired(_ outcome: ProfileFileLock.Outcome) throws -> ProfileFileLock {
            switch outcome {
            case .busy: throw Failure.busy
            case .failed: throw Failure.unavailable
            case .acquired(let lock): return lock
            }
        }

        static func matches(_ record: HostIntent.Record, counter: Int, running: Bool?) -> Bool {
            record.counter == counter && (running == nil || (record.desired == HostIntent.running) == running)
        }

        static func record(_ stored: HostStored<Data>) -> HostIntent.Record? {
            guard let data = stored.value, let text = String(data: data, encoding: .utf8),
                  case .object(let fields) = try? StrictJSON.parse(text),
                  let record = HostIntent.decode(stored).value,
                  fields.contains(where: { $0.0 == "counter" && $0.1 == .int(record.counter) })
            else { return nil }
            return record
        }

        func verify() throws {
            try upgrade.verify()
            try workerImage?.verify()
            guard intent.verifyName(), registryLock.verifyName(), UpgradeIntentStore.live.sameDataRoot,
                  try Binding.identity(host.descriptor) == binding.host,
                  try Binding.identity(shared.descriptor) == binding.shared,
                  try Binding.identity(intent.fd) == binding.intentLock,
                  try Binding.capture(generation: binding.generation, counter: binding.counter) == binding,
                  try checkedRegistry(shared) == doc, doc.record(AssistantProfile.defaultName)?.generation == binding.generation
            else { throw Failure.stale }
            guard doc.records.allSatisfy({ $0.state == "active" }) else { throw Failure.busy }
            guard let record = Self.record(host.read("intent.json")) else { throw Failure.unavailable }
            guard Self.matches(record, counter: binding.counter, running: running) else { throw Failure.stale }
        }
    }
}

extension HostPeer {
    /// The kernel supplies all three numbers. Comparing their decimal
    /// rendering also rejects padding, signs, overflow and extra fields.
    static func runnerFeatures(_ raw: String?, parent: Parent?) -> Set<String>? {
        guard let raw else { return nil }
        let tokens = raw.components(separatedBy: ",")
        var names = Set<String>()
        for token in tokens {
            let parts = token.components(separatedBy: "=")
            guard parts.count <= 2, parts.allSatisfy({ !$0.isEmpty }),
                  token.utf8.allSatisfy({ (33...126).contains($0) }),
                  names.insert(parts[0]).inserted else { return nil }
        }
        let features = Set(tokens)
        guard features.isSuperset(of: ["unified_updates", "host_api_max=1", "runner_v1"]) else { return nil }
        if let parent {
            guard parent.pid > 1, parent.seconds > 0, parent.micros < 1_000_000,
                  features.contains("runner_parent=\(parent.pid).\(parent.seconds).\(parent.micros)") else { return nil }
        } else if names.contains("runner_parent") { return nil }
        return features
    }

    static func runnerParent() -> Parent? {
        #if os(macOS)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard let current = parent(), proc_pidinfo(current.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), info.pbi_start_tvsec == current.seconds,
              info.pbi_start_tvusec == current.micros, getppid() == current.pid else { return nil }
        return current
        #else
        return nil
        #endif
    }

    static func runnerHost(_ state: HostContext.State, features: String?, current: Parent?) -> Bool {
        guard let current, state.parent == current, state.adopted, state.headless,
              !state.inherited, !state.supervised, state.hostValue == "mac-app/1", state.maximum == 1,
              let nonce = state.nonce, HostReport.identifier(nonce),
              HostContext.isInstanceID(state.instanceID), state.image > 0,
              let tokens = runnerFeatures(features, parent: nil) else { return false }
        return state.features == tokens
    }

    static func liveRunnerHost(_ launch: HostContext.State) -> Bool {
        guard let (state, hosted) = HostContext.directoryLaunch, hosted,
              state.instanceID == launch.instanceID, state.image == launch.image,
              state.nonce == launch.nonce, state.parent == launch.parent else { return false }
        return runnerHost(state, features: ProcessInfo.processInfo.environment[HostContext.featuresKey],
                          current: runnerParent())
    }

    /// Only setup-api extras-runner uses this local parent contract.
    static func runnerContract(_ environment: [String: String], parent: Parent?,
                               signedDevelopmentParent: () -> Bool) -> Bool {
        guard let parent, environment[Supervisor.supervisedKey] == nil,
              environment[ExtrasRunner.workerKey] == nil, environment[ExtrasRunner.launchKey] == nil else { return false }
        if HostContext.allKeys.allSatisfy({ environment[$0] == nil }) {
            // The original signed development peer uses no host variables.
            return adaCLIVersion.hasSuffix("-dev") && signedDevelopmentParent()
        }
        return environment[HostContext.hostKey] == "mac-app/1"
            && environment[HostContext.nonceKey] == nil && environment[HostContext.inheritedKey] == nil
            && environment[HostContext.instanceKey] == nil && environment[HostContext.imageKey] == nil
            && runnerFeatures(environment[HostContext.featuresKey], parent: parent) != nil
    }

    static func starter(_ expected: Parent?) -> Bool {
        guard let expected, runnerParent() == expected else { return false }
        return runnerContract(ProcessInfo.processInfo.environment, parent: expected) {
            signedDevelopmentStarter(expected)
        } && runnerParent() == expected
    }

    private static func signedDevelopmentStarter(_ expected: Parent) -> Bool {
        #if os(macOS)
        let attrs = [kSecGuestAttributePid: NSNumber(value: expected.pid)] as CFDictionary
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signingRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return matches(expected, current: parent(), pid: expected.pid,
                       valid: SecCodeCheckValidity(code, [], requirement) == errSecSuccess) && parent() == expected
        #else
        return false
        #endif
    }

    static func started(_ pid: Int32, by starter: Parent) -> Bool {
        #if os(macOS)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size
            && info.pbi_uid == geteuid() && info.pbi_ppid == UInt32(starter.pid) && runnerParent() == starter
        #else
        return false
        #endif
    }
}
