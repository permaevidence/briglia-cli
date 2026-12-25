import Foundation

extension ExtrasAPI {
    typealias Runner = ExtrasRunner

    /// An operation reserves its id before delivery. Bind even a lost first
    /// start to one launch, never to the next supervisor at the same path.
    /// No raw request, capability or caller-supplied path is persisted.
    struct Receipt: Codable, Equatable {
        let digest: String
        let target: String?
        let origin: String?

        static func reserve(_ input: Input, dir: HostDir, endpoint: Runner.Endpoint?,
                            spawning: Bool, validate: () throws -> Void) throws -> (receipt: Receipt, duplicate: Bool) {
            let name = "extras-op-" + ReleaseSecurity.digest(Data(input.id.utf8)) + ".json"
            let digest = input.launch(nil).proof("operation" + input.command.message
                + "/" + (input.instance ?? "") + "/" + input.root)
            if let stored = try Runner.read(Self.self, name, in: dir) {
                guard stored.digest == digest else { throw Failure.stale }
                if let endpoint, input.action != .status {
                    guard stored.target == endpoint.instance || (stored.origin != nil && stored.origin == endpoint.origin)
                    else { throw Failure.stale }
                }
                return (stored, true)
            }
            let receipt = Receipt(digest: digest, target: endpoint?.instance,
                                  origin: spawning ? HostContext.newInstanceID() : nil)
            try dir.replace(name, with: JSONEncoder().encode(receipt), validate: validate)
            return (receipt, false)
        }
    }

    static func execute(_ input: Input) throws -> Result {
        guard let parent = HostPeer.runnerParent(), HostPeer.starter(parent), let responder = ResponderIdentity.cdhash,
              MemberEntry.current == nil else { throw Failure.unavailable }
        guard input.root.utf8.elementsEqual(UpgradeIntentStore.live.root.path.utf8) else { throw Failure.stale }
        let binding = try Runner.Binding.capture(generation: input.main, counter: input.counter)
        let dir = try Runner.directory(.live)
        guard HostPeer.runnerParent() == parent else { throw Failure.stale }
        let serial = try Runner.Admission.lock("extras-api.lock", in: dir, create: true)
        defer { serial.release() }
        guard HostPeer.runnerParent() == parent else { throw Failure.stale }
        // `ExtrasBoot.app` sees by this time that the running app has asked.
        _ = futimens(serial.fd, nil)
        try MemberEntry.enterRunnerAPI()
        // Keep placement stable through the trampoline and mailbox waits.
        // Each new invocation pins the installation it actually runs from.
        guard case .acquired(let placement) = UpgradeFiles.holdInstallation() else { throw Failure.busy }
        defer { placement.release() }
        guard let image = FirstAddAdmission.executableIdentity else { throw Failure.unavailable }
        let launch = input.launch(binding)
        let installed: UpgradeBarrier.Installed?
        do {
            let admission = try FirstAddAdmission()
            installed = try verifyInstallation(image, responder: responder)
            try admission.verify()
        }
        let primary = try Primary.current(parent)
        var pinned: Primary.Launch?

        // The starter has already authenticated. Only status inspects intent
        // without acting on it, even when other actions also call latest().
        func inspectIntent() throws -> Runner.Admission {
            if let status = Runner.Admission.StatusRead(input, binding: binding, parent: parent,
                                                       environment: ProcessInfo.processInfo.environment) {
                return try status.admit()
            }
            return try binding.admit(running: input.action.running)
        }

        func validate() throws {
            guard try Primary.current(parent) == primary, serial.verifyName(), SoloPublication.admitted,
                  MemberEntry.current?.verifiesCurrentProcess() == true, placement.verifyName(),
                  FirstAddAdmission.executableIdentity == image, installationMatches(installed),
                  case .absent = UpgradeBarrier.journal(), UpgradeBarrier.current()?.isActive != true,
                  HostPeer.runnerParent() == parent else { throw Failure.stale }
        }

        func fresh() throws -> Runner.Admission {
            if primary == .foreign { throw Failure.stale }
            try validate()
            let evidence = try primary.corroborate(input, responder: responder)
            guard HostPeer.starter(parent) else { throw Failure.unavailable }
            let view = try inspectIntent()
            if case .hosted = primary {
                guard let evidence, evidence.hasExtras == (view.doc.records.count > 1),
                      pinned == nil || pinned == evidence else { throw Failure.stale }
                pinned = evidence
            }
            try view.verify()
            try validate()
            return view
        }

        func observe() throws -> Runner.Observation {
            // A Terminal default (including --all) never needs a host
            // report and always excludes a managed group start.
            if primary == .foreign {
                _ = try inspectIntent()
                try validate()
                return .foreign
            }
            let view = try fresh()
            let evidence = try Runner.observe(launch, in: dir, doc: view.doc)
            try view.verify()
            try validate()
            return evidence
        }

        func spawn(_ requested: Runner.Launch) throws -> Runner.Endpoint {
            var bound = requested
            guard case .vacant(let previous, let survivors, _) = try observe(),
                  input.action != .drain || survivors else { throw Failure.stale }
            bound.predecessor = previous
            // The detached runner repeats admission before touching the ledger.
            try validate()
            try AssistantControl.spawnSupervisor(registryPaths: .live, launch: bound)
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            repeat {
                if let endpoint = try Runner.read(Runner.Endpoint.self, Runner.address, in: dir),
                   endpoint.origin == requested.origin, endpoint.scope == launch.scope, endpoint.live(in: dir) {
                    return endpoint
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw Failure.incomplete
        }

        func latest(_ target: Runner.Endpoint) throws -> Runner.Status {
            let status = try Runner.status(launch, instance: target.instance, validate: validate)
            let view = try fresh()
            guard target.live(in: dir), try Runner.read(Runner.Endpoint.self, Runner.address, in: dir) == target,
                  status.registryAvailable, status.mainGeneration == input.main,
                  status.children.count == view.doc.records.count - 1,
                  Set(status.children.map(\.profile)).count == status.children.count,
                  status.children.allSatisfy({ row in
                      guard row.profile != AssistantProfile.defaultName, let r = view.doc.record(row.profile) else { return false }
                      return r.generation == row.generation && r.autostart == row.enabled
                  }) else { throw Failure.stale }
            try view.verify()
            return status
        }

        let result = try perform(input, dir: dir, launch: launch, validate: validate,
                           observe: observe, spawn: spawn, latest: latest,
                           send: { target, command in
            _ = try Runner.exchange(launch, instance: target.instance, stop: false,
                                    paths: .live, timeout: 4, command: command, validate: validate)
        }, leave: {
            _ = try fresh()
            try ExtrasBoot.makeWay(now: true)
        }, shutdown: { target in
            _ = try fresh()
            try Runner.shutdown(launch, instance: target.instance, command: input.command, validate: validate)
            // flock is released during exit, just before the process
            // disappears from the table. Re-observe after that interval.
            let leader = Runner.Worker(pid: target.pid, start: target.start, instance: target.instance)
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while !leader.gone && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
            guard leader.gone else { throw Failure.incomplete }
        })
        try validate()
        return result
    }

    /// The same state machine runs against deterministic, isolated peers
    /// in the contract tests. Each callback obtains new evidence.
    static func perform(_ input: Input, dir: HostDir, launch: Runner.Launch,
                        validate: () throws -> Void = {},
                        observe: () throws -> Runner.Observation,
                        spawn: (Runner.Launch) throws -> Runner.Endpoint,
                        latest: (Runner.Endpoint) throws -> Runner.Status,
                        send: (Runner.Endpoint, Runner.Command) throws -> Void,
                        leave: () throws -> Void = { throw Failure.incomplete },
                        shutdown: (Runner.Endpoint) throws -> Void) throws -> Result {
        let initial = try observe()
        let active: Runner.Endpoint?
        var needsLaunch = false
        switch initial {
        case .independent, .foreign, .unknown:
            _ = try Receipt.reserve(input, dir: dir, endpoint: nil, spawning: false, validate: validate)
            if input.action == .drain, case .independent = initial {
                // An Off in the app means every assistant.
                try leave()
                return try observe().result
            }
            if input.action == .stop || input.action == .drain { throw Failure.incomplete }
            return initial.result
        case .active(let endpoint):
            guard input.instance == nil || input.instance == endpoint.instance else { throw Failure.stale }
            active = endpoint
        case .vacant(let previous, let survivors, _):
            if let expected = input.instance, previous?.instance != expected || previous?.scope != launch.scope {
                throw Failure.stale
            }
            if input.action == .retry { throw Failure.stale }
            if input.action == .stop && survivors { throw Failure.incomplete }
            if input.action == .status || (input.action == .drain && !survivors) {
                _ = try Receipt.reserve(input, dir: dir, endpoint: nil, spawning: false, validate: validate)
                let current = try observe()
                guard case .vacant(let last, let remaining, _) = current, last == previous,
                      input.action != .drain || !remaining else { throw Failure.incomplete }
                return current.result
            }
            needsLaunch = input.action == .start || input.action == .drain
            active = input.action == .stop ? previous : nil
        }

        let (receipt, duplicate) = try Receipt.reserve(input, dir: dir, endpoint: active, spawning: needsLaunch,
                                                       validate: validate)
        var target = active
        if needsLaunch {
            guard !duplicate, let origin = receipt.origin else { throw Failure.incomplete }
            var bound = launch
            bound.origin = origin
            target = try spawn(bound)
            guard target?.origin == origin else { throw Failure.stale }
        }
        guard let target, target.scope == launch.scope else { throw Failure.incomplete }

        if input.action == .stop || input.action == .drain {
            if input.action == .drain {
                guard try latest(target).drainOnly else { throw Failure.stale }
            }
            do {
                try shutdown(target)
                guard case .vacant(let previous, false, let rows) = try observe(), previous == target else {
                    throw Failure.incomplete
                }
                return .init(state: .stopped, children: rows)
            } catch { throw Failure.incomplete }
        }

        if input.action == .retry || (input.action == .start && !needsLaunch) {
            let status = try latest(target)
            guard !status.stopping, !status.drainOnly else { throw Failure.busy }
            if input.action == .retry {
                guard let row = status.children.first(where: { $0.profile == input.profile }),
                      row.generation == input.generation, row.enabled, duplicate || row.state == .parked
                else { throw Failure.stale }
            }
            var command = input.command
            command.replay = duplicate && command.action == .retry
            try send(target, command)
        }
        let status = try latest(target)
        return .init(state: status.stopping || status.drainOnly ? .stopping : .running,
                     instance: status.instance, children: status.children)
    }

    static func installationMatches(_ expected: UpgradeBarrier.Installed?) -> Bool {
        switch UpgradeBarrier.recordOfRunning() {
        case .absent: return expected == nil
        case .value(let record): return record == expected
        case .malformed: return false
        }
    }

    static func verifyInstallation(_ image: HostDir.FileIdentity, responder: String) throws -> UpgradeBarrier.Installed? {
        guard FirstAddAdmission.executableIdentity == image, ResponderIdentity.compute() == responder,
              try ExtrasBoot.executable(fallback: UpgradeService.executableURL) == UpgradeService.executableURL
        else { throw Failure.unavailable }
        let installed = try installation(UpgradeBarrier.recordOfRunning(),
                                         validated: { UpgradeBarrier.validatedInstalled() },
                                         disk: { UpgradeBarrier.releaseIdentity(of: UpgradeService.executableURL) })
        guard image == FirstAddAdmission.executableIdentity, ResponderIdentity.compute() == responder
        else { throw Failure.stale }
        return installed
    }

    static func installation(_ stored: UpgradeBarrier.ReadResult<UpgradeBarrier.Installed>,
                             validated: () -> UpgradeBarrier.Installed?,
                             disk: () -> UpgradeBarrier.ReleaseIdentity?) throws -> UpgradeBarrier.Installed? {
        switch stored {
        case .malformed: throw Failure.unavailable
        case .value(let record):
            guard record.sequence == ReleaseSequence.compiled, record.version == adaCLIVersion,
                  validated() == record else { throw Failure.stale }
            return record
        case .absent:
            guard let disk = disk(),
                  disk.version == adaCLIVersion, disk.sequence == ReleaseSequence.compiled else { throw Failure.unavailable }
            return nil
        }
    }
}
