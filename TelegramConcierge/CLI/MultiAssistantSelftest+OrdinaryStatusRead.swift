import Foundation

extension ProfileHarness {
    /// Independent opens on private files, with no live admission or peer.
    func ordinaryStatusReadSection() throws {
        typealias Runner = ExtrasRunner
        typealias Admission = Runner.Admission
        typealias Failure = Runner.Failure
        guard only == "ordinary-status-read", root.lastPathComponent.hasPrefix("briglia-pst-"),
              exe.lastPathComponent == Self.exeName, exe.deletingLastPathComponent().path == root.path
        else { throw Failure.invalid }
        let fm = FileManager.default
        let data = root.appendingPathComponent("ordinary-status")
        let folder = data.appendingPathComponent("host")
        let file = folder.appendingPathComponent("intent.lock")
        let paths = AssistantRegistry.Paths(root: data.appendingPathComponent("shared"))
        try PrivateStorage.ensureDirectory(folder)
        try PrivateStorage.ensureDirectory(paths.root)
        let base = UpgradeIntentStore(root: data)
        let host = try UpgradeFiles.folder(folder, create: false)
        let dir = try Runner.directory(paths)
        let main = "00000000-0000-0000-0000-000000000001"
        let work = "00000000-0000-0000-0000-000000000002"
        let instance = String(repeating: "c", count: 32)
        let parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        let environment = [HostContext.hostKey: "mac-app/1",
                           HostContext.featuresKey: "unified_updates,host_api_max=1,runner_v1,runner_parent=31.123.7"]
        func input(_ action: ExtrasAPI.Action, target: String? = nil) throws -> ExtrasAPI.Input {
            var fields: [String: StrictJSON.Value] = [
                "v": .int(1), "action": .string(action.rawValue), "counter": .int(7),
                "owner": .string(String(repeating: "a", count: 32)),
                "request_id": .string(String(repeating: "b", count: 32)),
                "main_generation": .string(main), "data_root": .string(data.path)
            ]
            if let target { fields["instance"] = .string(target) }
            if action == .retry {
                fields["profile"] = .string("work")
                fields["generation"] = .string(work)
            }
            return try ExtrasAPI.Input(fields)
        }
        func refused(_ code: Failure, _ body: () throws -> Void) -> Bool {
            do { try body(); return false } catch { return (error as? Failure) == code }
        }
        func capture() throws -> Runner.Binding {
            try Runner.Binding.capture(generation: main, counter: 7, base: base, paths: paths)
        }
        let running = HostIntent.Record(desired: HostIntent.running, counter: 7, writer: "starter", at: 1)
        let bytes = try JSONEncoder().encode(running)
        try host.replace("intent.json", with: bytes)
        try host.replace("intent.lock", with: Data("original".utf8))
        let original = host.readIdentified("intent.json")
        let binding = try capture()
        let request = try input(.status)
        func selection(_ value: ExtrasAPI.Input) -> Admission.StatusRead? {
            Admission.StatusRead(value, binding: binding, parent: parent, environment: environment)
        }
        func take(_ value: ExtrasAPI.Input) throws -> ProfileFileLock {
            try Admission.lockIntent(in: host, status: selection(value))
        }
        let targeted = try input(.status, target: instance)
        check("OSR01 ordinary discovery and targeted status both qualify",
              selection(request) != nil && selection(targeted) != nil)
        check("OSR02 legacy peer and wrong parent cannot select a shared read",
              Admission.StatusRead(request, binding: binding, parent: parent, environment: [:]) == nil &&
              Admission.StatusRead(request, binding: binding, parent: .init(pid: 31, seconds: 123, micros: 8),
                                   environment: environment) == nil)

        do {
            // A Mac-style read-only, nonblocking SH is already held.
            let mac = try PhonePrivateFile.lock(file)
            defer { mac.release() }
            let read = try take(request)
            defer { read.release() }
            check("OSR03 status reads the same running intent alongside the starter",
                  read.fd != mac.fd && read.verifyName() && Admission.record(host.read("intent.json")) == running)
            check("OSR04 both descriptors pin the captured intent lock",
                  try Runner.Binding.identity(mac.fd) == binding.intentLock &&
                      Runner.Binding.identity(read.fd) == binding.intentLock)
            func exclusive(_ value: ExtrasAPI.Input) -> Bool {
                selection(value) == nil && refused(.busy) { try take(value).release() }
            }
            check("OSR05 start remains exclusive", try exclusive(input(.start)))
            check("OSR06 retry remains exclusive", try exclusive(input(.retry, target: instance)))
            check("OSR07 stop remains exclusive", try exclusive(input(.stop, target: instance)))
            check("OSR08 drain remains exclusive", try exclusive(input(.drain)))
            check("OSR09 generic admission and worker locks remain exclusive",
                  refused(.busy) { try Admission.lockIntent(in: host, status: nil).release() } &&
                  refused(.busy) { try Admission.lock("intent.lock", in: host, create: false).release() })
        }
        do {
            let read = try take(targeted)
            defer { read.release() }
            // No other reader can mask a missing lock here.
            let busy: Bool
            switch host.lockOutcome("intent.lock", waitSeconds: 0, create: false) {
            case .busy: busy = true
            case .acquired, .failed: busy = false
            }
            check("OSR10 status alone excludes a host writer", busy)
            let mac = try PhonePrivateFile.lock(file)
            defer { mac.release() }
            check("OSR11 a later starter read coexists with targeted status", read.verifyName() && mac.fd != read.fd)
        }
        do {
            let writer = try Admission.lock("intent.lock", in: host, create: false)
            defer { writer.release() }
            check("OSR12 an exclusive writer makes both status forms busy",
                  refused(.busy) { try take(request).release() } && refused(.busy) { try take(targeted).release() })
            check("OSR13 contention leaves the writer in place",
                  try writer.verifyName() && Runner.Binding.identity(writer.fd) == binding.intentLock &&
                      (try? PhonePrivateFile.lock(file)) == nil)
        }
        let after = host.readIdentified("intent.json")
        check("OSR14 inspection preserves the binding, contents and file identities",
              try capture() == binding && original.identity != nil && after.identity == original.identity &&
                  after.stored.value == bytes && host.read("intent.lock").value == Data("original".utf8) &&
                  Set(fm.contentsOfDirectory(atPath: folder.path)) == ["intent.json", "intent.lock"])

        let serial = try Admission.lock("extras-api.lock", in: dir, create: true)
        defer { serial.release() }
        do {
            let read = try take(request)
            defer { read.release() }
            let registry = try Admission.lock("registry.lock", in: dir, create: true)
            defer { registry.release() }
            check("OSR15 API and registry locks still exclude readers",
                  (try? PhonePrivateFile.lock(paths.root.appendingPathComponent("extras-api.lock"))) == nil &&
                  (try? PhonePrivateFile.lock(paths.lock)) == nil && serial.verifyName() && registry.verifyName())
        }
        let receipt = try ExtrasAPI.Receipt.reserve(request, dir: dir, endpoint: nil, spawning: false, validate: {})
        let replay = try ExtrasAPI.Receipt.reserve(request, dir: dir, endpoint: nil, spawning: false, validate: {})
        check("OSR16 status reserves one replayable receipt",
              !receipt.duplicate && replay.duplicate && receipt.receipt == replay.receipt && receipt.receipt.origin == nil)
        check("OSR17 reuse for a different action stays stale", refused(.stale) {
            _ = try ExtrasAPI.Receipt.reserve(input(.start), dir: dir, endpoint: nil, spawning: false, validate: {})
        })

        let stopped = HostIntent.Record(desired: HostIntent.stopped, counter: 8, writer: "cli", at: 2)
        try host.replace("intent.json", with: JSONEncoder().encode(stopped))
        do {
            let read = try take(request)
            defer { read.release() }
            guard let record = Admission.record(host.read("intent.json")) else { throw Failure.unavailable }
            check("OSR18 status still refuses a stale intent counter",
                  !Admission.matches(record, counter: binding.counter, running: request.action.running))
            check("OSR19 current stopped intent permits status and stop but refuses start",
                  Admission.matches(record, counter: 8, running: nil) &&
                  Admission.matches(record, counter: 8, running: false) &&
                  !Admission.matches(record, counter: 8, running: true))
        }
        let bad = #"{"schema":1,"desired":"running","counter":7,"counter":7,"writer":"starter","at":1}"#
        try host.replace("intent.json", with: Data(bad.utf8))
        do {
            let read = try take(request)
            defer { read.release() }
            check("OSR20 duplicate counter is malformed even if both values match",
                  Admission.record(host.read("intent.json")) == nil)
        }
        try host.replace("intent.json", with: bytes)
        let held = try take(request)
        defer { held.release() }
        let former = folder.appendingPathComponent("former")
        try fm.moveItem(at: file, to: former)
        check("OSR21 a missing intent lock fails without recreation",
              !held.verifyName() && refused(.unavailable) { try take(request).release() } &&
              !fm.fileExists(atPath: file.path))
        try fm.createSymbolicLink(at: file, withDestinationURL: former)
        check("OSR22 a symlink to the original inode is refused",
              refused(.unavailable) { try take(request).release() } && (try? capture()) == nil)
        try fm.removeItem(at: file)
        try fm.linkItem(at: former, to: file)
        check("OSR23 a multiply linked lock is refused",
              refused(.unavailable) { try take(request).release() } && (try? capture()) == nil)
        try fm.removeItem(at: file)
        try host.replace("intent.lock", with: Data())
        let replacement = try capture()
        check("OSR24 substitution invalidates the descriptor and authenticated scope",
              try !held.verifyName() && Runner.Binding.identity(held.fd) == binding.intentLock &&
                  replacement.intentLock != binding.intentLock && replacement.scope != binding.scope)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        check("OSR25 a nonprivate intent lock cannot be captured", (try? capture()) == nil)
    }
}
