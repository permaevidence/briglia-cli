import Foundation

/// Synthetic files of an update for the selftests' own folders.
enum UpdateFixture {
    static func record(_ sequence: Int, version: String = adaCLIVersion,
                       executable: String = UpgradeService.executableURL.path) -> UpgradeBarrier.Installed {
        .init(version: version, sequence: sequence, executable: executable,
              binarySHA256: String(repeating: "1", count: 64), bundleHash: "absent")
    }

    static func journal(_ phase: UpgradeBarrier.Phase) -> UpgradeBarrier.Journal {
        let old = UpgradeBarrier.Identity(binarySHA256: "old", bundleHash: "old")
        let new = UpgradeBarrier.Identity(binarySHA256: "new", bundleHash: "new")
        return .init(barrierId: "fixture", phase: phase, old: old, new: new, newVersion: adaCLIVersion,
                     newSequence: ReleaseSequence.compiled, executable: "/fixture/program", bundle: "/fixture/bundle",
                     backupBinary: "/fixture/old-program", backupBundle: "/fixture/old-bundle",
                     stagedBinary: "/fixture/new-program", stagedBundle: "/fixture/new-bundle", bundleExisted: true)
    }

    static func barrier(_ state: UpgradeBarrier.State) -> UpgradeBarrier.Record {
        .init(id: "fixture", state: state, targetVersion: adaCLIVersion, targetSequence: ReleaseSequence.compiled,
              openedAt: Date(timeIntervalSince1970: 1), coordinator: .init(lease: "", pid: 0, processStartTime: ""),
              participants: nil, committedBinarySHA256: nil, reason: nil)
    }
}

extension ProfileHarness {
    /// Synthetic process and installation evidence. Only receipts use the
    /// harness's private scratch directory. No daemon or probe is started.
    func ordinaryRunnerSection() {
        ordinaryParent()
        ordinaryInstallation()
        do {
            try ordinaryOldRecord()
            try ordinaryPrimary()
            try ordinaryCycle()
        } catch { check("ordinary runner fixture completed", false, "\(error)") }
    }

    private func ordinaryParent() {
        let parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        let reused = HostPeer.Parent(pid: 31, seconds: 123, micros: 8)
        let features = "unified_updates,host_api_max=1,runner_v1"
        let stamp = "runner_parent=31.123.7"
        let env = [HostContext.hostKey: "mac-app/1", HostContext.featuresKey: features + "," + stamp]
        var fallback = false
        func accepts(_ values: [String: String], _ current: HostPeer.Parent?) -> Bool {
            HostPeer.runnerContract(values, parent: current) { fallback = true; return true }
        }
        check("ordinary runner needs the exact kernel parent",
              accepts(env, parent) && !accepts(env, nil) && !accepts(env, reused))
        check("ordinary runner does not pass its contract to workers", HostContext.independentEnvironment(env).isEmpty)
        check("ordinary unsigned parent without opt-in stays refused",
              !HostPeer.runnerContract([:], parent: parent) { false })
        for token in ["31.123.07", "+31.123.7", "31.0123.7", "31.123.-7", "31.123.7.", "31.123",
                      "32.123.7", "31.124.7", "31.123.1000000", "31.123.18446744073709551616"] {
            var bad = env
            bad[HostContext.featuresKey] = features + ",runner_parent=" + token
            check("ordinary runner rejects malformed or wrong incarnation \(token)", !accepts(bad, parent))
        }
        for value in [features, stamp, features + ", " + stamp, features + "," + stamp + "," + stamp,
                      features + "," + stamp + ",host_api_max=2", features + "," + stamp + ",",
                      "runner_v1,host_api_max=1," + stamp, "unified_updates,host_api_max=1," + stamp,
                      "unified_updates,runner_v1," + stamp] {
            var bad = env
            bad[HostContext.featuresKey] = value
            check("ordinary runner requires an unambiguous feature list", !accepts(bad, parent))
        }
        for key in [HostContext.hostKey, HostContext.nonceKey, HostContext.inheritedKey, Supervisor.supervisedKey,
                    HostContext.imageKey, HostContext.instanceKey, ExtrasRunner.workerKey, ExtrasRunner.launchKey] {
            var bad = env
            bad[key] = "1"
            check("ordinary runner rejects conflicting \(key)", !accepts(bad, parent))
        }
        check("a bad contract cannot fall back to signature approval", !fallback)
        #if os(Linux)
        check("Linux cannot authorize ordinary control", HostPeer.runnerParent() == nil && !HostPeer.starter(parent))
        #endif

        var main = HostContext.State()
        main.adopted = true
        main.headless = true
        main.hostValue = "mac-app/1"
        main.nonce = "launch"
        main.instanceID = String(repeating: "a", count: 32)
        main.features = Set(features.components(separatedBy: ","))
        main.parent = parent
        func hosted(_ state: HostContext.State, _ current: HostPeer.Parent?) -> Bool {
            HostPeer.runnerHost(state, features: features, current: current)
        }
        check("hosted creation needs the adopted parent, without a setup parent token",
              hosted(main, parent) && !hosted(main, reused) && !hosted(main, nil))
        let changes: [(inout HostContext.State) -> Void] = [
            { $0.adopted = false }, { $0.headless = false }, { $0.hostValue = nil }, { $0.hostValue = "1" },
            { $0.nonce = nil }, { $0.nonce = "" }, { $0.instanceID = "" }, { $0.image = 0 },
            { $0.inherited = true }, { $0.supervised = true }, { $0.features.remove("runner_v1") },
            { $0.features.remove("unified_updates") }, { $0.parent = nil }, { $0.maximum = 2 }
        ]
        for change in changes {
            var invalid = main
            change(&invalid)
            check("hosted creation refuses an incomplete or foreign launch", !hosted(invalid, parent))
        }
    }

    private func ordinaryInstallation() {
        typealias Record = UpgradeBarrier.Installed
        let disk = UpgradeBarrier.ReleaseIdentity(version: adaCLIVersion, sequence: ReleaseSequence.compiled)
        let record = Record(version: disk.version, sequence: disk.sequence, executable: exe.path,
                            binarySHA256: "binary", bundleHash: "bundle")
        func accepts(_ stored: UpgradeBarrier.ReadResult<Record>, _ validated: Record?,
                     _ probe: UpgradeBarrier.ReleaseIdentity?) -> Bool {
            do {
                _ = try ExtrasAPI.installation(stored, validated: { validated }, disk: { probe })
                return true
            } catch { return false }
        }
        check("no record requires the running release identity on disk", accepts(.absent, nil, disk)
              && !accepts(.absent, nil, nil)
              && !accepts(.absent, nil, .init(version: disk.version + ".1", sequence: disk.sequence))
              && !accepts(.absent, nil, .init(version: disk.version, sequence: disk.sequence + 1)))
        var replaced = record
        replaced.binarySHA256 = "other"
        var newer = record
        newer.sequence += 1
        var different = record
        different.version += ".1"
        check("no probe fallback for a corrupt, stale or mixed installation",
              accepts(.value(record), record, nil) && !accepts(.malformed("bad"), nil, disk)
              && !accepts(.value(record), nil, disk) && !accepts(.value(record), replaced, disk)
              && !accepts(.value(newer), newer, disk) && !accepts(.value(different), different, disk))
        typealias Worker = ExtrasBoot.WorkerImage
        check("only a higher sequence lets a surviving supervisor follow another validated image",
              Worker.accepts(record, running: { true }) && !Worker.accepts(record, running: { false })
              && !Worker.accepts(different, running: { true }) && Worker.accepts(newer, running: { false }))
    }

    /// The installer puts a program in place without writing the record, so
    /// the one of the last update stays behind with its lower number.
    private func ordinaryOldRecord() throws {
        typealias Barrier = UpgradeBarrier
        let paths = Barrier.Paths(root: root.appendingPathComponent("ordinary-old-record", isDirectory: true))
        let running = ReleaseSequence.compiled
        func reads(_ sequence: Int) throws -> String {
            let record = UpdateFixture.record(sequence)
            try Barrier.writeFile(record, to: paths.installed)
            switch Barrier.recordOfRunning(paths) {
            case .absent: return "none"
            case .value(let found): return found == record ? "kept" : "changed"
            case .malformed: return "unreadable"
            }
        }
        var missing = false
        if case .absent = Barrier.recordOfRunning(paths) { missing = true }
        check("the record of an update from before the program was installed by hand counts as none",
              try missing && reads(running - 1) == "none" && reads(1) == "none")
        check("a record with the same number, a higher one or no real one counts as it stands", try
              reads(running) == "kept" && reads(running + 1) == "kept" && reads(0) == "kept" && reads(-1) == "kept")
        try Data("damaged".utf8).write(to: paths.installed)
        var damaged = false
        if case .malformed = Barrier.recordOfRunning(paths) { damaged = true }
        check("an unreadable record is never taken for an old one", damaged)

        // The new program is in place before its record is written, and it
        // is taken out again before the update counts as undone.
        for phase in [Barrier.Phase.prepared, .moving, .placed, .verified, .committed] {
            try Barrier.writeJournal(UpdateFixture.journal(phase), paths)
            check("in the middle of an update the old record stands (\(phase.rawValue))", try reads(running - 1) == "kept")
        }
        try Data("damaged".utf8).write(to: paths.journal)
        check("the old record stands while nobody can tell how far the update is", try reads(running - 1) == "kept")
        try FileManager.default.removeItem(at: paths.journal)
        for state in [Barrier.State.open, .committed, .stuck] {
            try Barrier.writeBarrier(UpdateFixture.barrier(state), paths)
            check("the old record stands until the update has ended (\(state.rawValue))", try reads(running - 1) == "kept")
        }
        for state in [Barrier.State.closed, .cancelled] {
            try Barrier.writeBarrier(UpdateFixture.barrier(state), paths)
            check("after an update that was finished or undone an old record counts as none again (\(state.rawValue))", try
                  reads(running - 1) == "none" && reads(running + 1) == "kept")
        }

        // Without a record the program on disk still has to be this one.
        typealias Disk = UpgradeBarrier.ReleaseIdentity
        func accepts(_ disk: Disk?) -> Bool {
            (try? ExtrasAPI.installation(Barrier.recordOfRunning(paths), validated: { nil }, disk: { disk }) == nil) == true
        }
        _ = try reads(running - 1)
        check("beside an old record the program on disk is still checked",
              accepts(Disk(version: adaCLIVersion, sequence: running)) && !accepts(nil)
              && !accepts(Disk(version: adaCLIVersion, sequence: running - 1))
              && !accepts(Disk(version: adaCLIVersion + ".1", sequence: running)))
    }

    private func ordinaryInput(_ action: String, counter: Int, instance: String? = nil) throws -> ExtrasAPI.Input {
        var fields: [String: StrictJSON.Value] = [
            "v": .int(1), "action": .string(action), "owner": .string(String(repeating: "a", count: 32)),
            "request_id": .string(String(repeating: String(counter), count: 32)),
            "main_generation": .string("00000000-0000-0000-0000-000000000001"),
            "counter": .int(counter), "data_root": .string(root.path)
        ]
        if let instance { fields["instance"] = .string(instance) }
        return try ExtrasAPI.Input(fields)
    }

    private func ordinaryPrimary() throws {
        let input = try ordinaryInput("start", counter: 1)
        let member = MemberLease.Sidecar(role: "assistant", coordinator: false, recovery: false, pid: 321,
            processStartTime: "mac:456.7", incarnation: "00000000-0000-0000-0000-000000000002",
            releaseSequence: ReleaseSequence.compiled, sessionKind: "daemon", profile: "default", executable: exe.path)
        let hash = String(repeating: "b", count: 40)
        let facts: [String: Any] = ["runner_api": 1, "main_generation": input.main, "registry": true,
            "has_extras": true, "runner_launch": ["incarnation": member.incarnation, "cdhash": hash]]
        let status: [String: Any] = [
            "type": "host_status_result", "mode": "full", "host_api": 1, "pid": 321, "start_time": 456,
            "instance_id": String(repeating: "c", count: 32), "image": 1, "data_root": input.root,
            "version": adaCLIVersion, "sequence": adaCLIReleaseSequence, "intent_counter": 1,
            "owner": ["kind": "host", "nonce": "launch"], "admission": "open", "assistants": facts,
            "updates": ["managed": false, "executable": exe.path] as [String: Any]
        ]
        func accepted(_ reply: [String: Any]) -> Bool {
            (try? ExtrasAPI.Primary.evidence(reply, input: input, member: member, responder: hash)) != nil
        }
        let wire = try JSONSerialization.data(withJSONObject: status)
        let decoded = try JSONSerialization.jsonObject(with: wire) as? [String: Any]
        check("live primary needs no managed update report", accepted(decoded ?? [:]))
        for key in status.keys {
            var missing = status
            missing[key] = nil
            check("ordinary primary needs \(key)", !accepted(missing))
        }
        let changes: [String: Any] = ["pid": 322, "start_time": 457, "image": true, "instance_id": "old",
            "intent_counter": 2, "admission": "closing", "version": adaCLIVersion + ".1",
            "sequence": adaCLIReleaseSequence + 1, "owner": ["kind": "terminal_daemon", "nonce": "launch"],
            "updates": ["managed": true, "executable": "/other"] as [String: Any]]
        for (key, value) in changes {
            var bad = status
            bad[key] = value
            check("ordinary primary refuses wrong \(key)", !accepted(bad))
        }
        for key in facts.keys {
            var incomplete = facts
            incomplete[key] = nil
            var bad = status
            bad["assistants"] = incomplete
            bad["updates"] = ["managed": true, "executable": exe.path] as [String: Any]
            check("a managed report cannot replace \(key)", !accepted(bad))
        }
        var noNonce = status
        noNonce["owner"] = ["kind": "host"]
        var wrongAPI = status
        var invalid = facts
        invalid["runner_api"] = true
        wrongAPI["assistants"] = invalid
        check("primary needs a launch nonce and integer runner API", !accepted(noNonce) && !accepted(wrongAPI))
        for launch in [["incarnation": "other", "cdhash": hash], ["incarnation": member.incarnation, "cdhash": "other"]] {
            var stale = facts
            stale["runner_launch"] = launch
            var bad = status
            bad["assistants"] = stale
            check("ordinary primary rejects another lease or binary", !accepted(bad))
        }
    }

    private func ordinaryCycle() throws {
        typealias Runner = ExtrasRunner
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("ordinary-cycle"))
        try PrivateStorage.ensureDirectory(paths.root)
        let dir = try Runner.directory(paths)
        let disabled = Runner.Row(profile: "rest", generation: "00000000-0000-0000-0000-000000000003",
                                  enabled: false, state: .disabled, instance: nil)
        func rows(_ running: Bool) -> [Runner.Row] {
            [.init(profile: "work", generation: "00000000-0000-0000-0000-000000000004",
                   enabled: true, state: running ? .running : .stopped,
                   instance: running ? String(repeating: "d", count: 32) : nil), disabled]
        }
        var current = Runner.Observation.vacant(previous: nil, survivors: false, rows: rows(false))
        var starts = 0
        var parentPresent = false
        var survivors = true
        func dispatch(_ input: ExtrasAPI.Input) throws -> ExtrasAPI.Result {
            try ExtrasAPI.perform(input, dir: dir, launch: input.launch(nil), validate: {
                guard parentPresent else { throw Runner.Failure.stale }
            }, observe: { current }, spawn: { request in
                starts += 1
                let id = String(repeating: starts == 1 ? "b" : "c", count: 32)
                let endpoint = Runner.Endpoint(scope: request.scope, instance: id, pid: 321, start: "mac:456.7",
                                               device: 1, inode: 2, origin: request.origin)
                current = .active(endpoint)
                return endpoint
            }, latest: { endpoint in
                .init(instance: endpoint.instance, mainGeneration: input.main, drainOnly: false,
                      stopping: false, registryAvailable: true, children: rows(true))
            }, send: { _, _ in throw Runner.Failure.invalid }, shutdown: { target in
                current = .vacant(previous: target, survivors: survivors, rows: rows(false))
            })
        }
        let on = try ordinaryInput("start", counter: 1)
        check("parent loss vetoes receipt and launch", (try? dispatch(on)) == nil && starts == 0)
        parentPresent = true
        let first = try dispatch(on)
        guard let instance = first.instance, case .active(let target) = current else { throw Runner.Failure.invalid }
        let off = try ordinaryInput("stop", counter: 2, instance: instance)
        check("ordinary stop with survivors stays incomplete", (try? dispatch(off)) == nil)
        survivors = false
        current = .vacant(previous: target, survivors: false, rows: rows(false))
        let stopped = try dispatch(off)
        let again = try dispatch(ordinaryInput("start", counter: 3))
        check("On, confirmed Off and fresh On retain disabled rows",
              first.state == .running && first.children == rows(true) && starts == 2 &&
              stopped.state == .stopped && stopped.children == rows(false) &&
              again.state == .running && again.instance != instance && again.children == rows(true))
    }
}
