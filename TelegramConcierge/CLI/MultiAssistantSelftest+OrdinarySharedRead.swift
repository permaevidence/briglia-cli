import BrigliaLink
import Dispatch
import Foundation

extension ProfileHarness {
    func ordinarySharedReadSection() throws {
        guard only == "ordinary-shared-read", root.lastPathComponent.hasPrefix("briglia-pst-"),
              exe.lastPathComponent == Self.exeName, exe.deletingLastPathComponent().path == root.path,
              AssistantProfile.isDefault else { throw ExtrasRunner.Failure.invalid }
        try SelftestFolders.use(root)
        try StoragePaths.ensureRootsChecked()
        let store = UpgradeIntentStore(root: StoragePaths.dataRoot, hostUpdates: HostUpdates(currentParent: nil))
        guard store.root.path.hasPrefix(root.path + "/"), UpgradeIntentStore.live.root == store.root else {
            throw ExtrasRunner.Failure.invalid
        }
        try sharedSnapshots(store)
        try sharedProcessReads()
    }

    private func sharedSnapshots(_ store: UpgradeIntentStore) throws {
        let fm = FileManager.default
        let now = 1_800_000_000
        let folder = store.root.appendingPathComponent("upgrade")
        let intents = folder.appendingPathComponent("intents")
        let lock = folder.appendingPathComponent("intents.lock")
        let generation = folder.appendingPathComponent("generation")
        let epoch = UpgradeGeneration(generation: 7, seed: "00000000-0000-0000-0000-000000000001")

        func status(blocked: Bool = false) -> UpgradeStatus {
            UpgradeStatus(now: now, blocked: blocked, store: store)
        }
        func wire(_ host: [String: Any]) throws -> LinkJSON {
            let bytes = try JSONSerialization.data(withJSONObject: host, options: [.sortedKeys])
            return try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 65536)
        }
        func busy(_ operation: () throws -> Void) -> Bool {
            do { try operation(); return false }
            catch UpgradeRefusal.busy { return true }
            catch { return false }
        }
        func contents() throws -> [String: Data] {
            var result: [String: Data] = [:]
            for name in try fm.subpathsOfDirectory(atPath: store.root.path) {
                let url = store.root.appendingPathComponent(name)
                let attributes = try fm.attributesOfItem(atPath: url.path)
                guard let inode = attributes[.systemFileNumber] as? NSNumber,
                      let mode = attributes[.posixPermissions] as? NSNumber else { throw ExtrasRunner.Failure.invalid }
                let key = "\(name) \(inode) \(mode)"
                if attributes[.type] as? FileAttributeType == .typeDirectory { result[key] = Data() }
                else { result[key] = try Data(contentsOf: url) }
            }
            return result
        }

        let absent = status()
        let unavailable = try wire(absent.host)
        let phone = absent.phone
        let nulls = ["generation", "token", "upgrade_token", "active", "app_step_wanted"]
        let hostKeys = Set(nulls + ["schema", "managed", "check_enabled", "executable", "cli", "notices", "host_report_at", "automatic_requests"])
        func unknown() throws -> Bool {
            guard case .notKnown = store.read(now: now) else { return false }
            let value = status()
            return try !value.available && wire(value.host) == unavailable && value.phone == phone
        }
        guard case .absent = store.read(now: now) else { throw ExtrasRunner.Failure.invalid }
        check("SHR01 absence creates nothing and preserves schema 1 with null evidence",
              !fm.fileExists(atPath: folder.path) && !absent.available && unavailable.member("schema") == .integer(1) &&
              unavailable.member("automatic_requests") == .integer(1) &&
              Set(unavailable.members?.map(\.name) ?? []) == hostKeys && nulls.allSatisfy { unavailable.member($0) == .null })
        check("SHR02 unavailable phone status has no actions or busy signal",
              phone?.member("snapshot_busy") == nil && phone?.member("active") == .null &&
              phone?.member("can_update") == .bool(false) && phone?.member("can_cancel") == .bool(false))
        try PrivateStorage.ensureDirectory(folder)
        check("SHR03 an incomplete store stays unknown and empty",
              try unknown() && fm.contentsOfDirectory(atPath: folder.path).isEmpty)

        let old = UpgradeIntent(id: String(repeating: "a", count: 32), generation: 7, now: now - 31 * 86400,
                                selection: UpgradeSelection(), authority: .terminal)
        let temporary = ".\(old.id).json.tmp-00000000-0000-0000-0000-000000000002"
        try store.withFiles(create: true) { files in
            try files.write(epoch, "generation")
            try files.save(old)
            try files.intents.replace(temporary, with: Data("unfinished".utf8))
        }
        let before = try contents()
        let healthy = status()
        let host = healthy.host
        check("SHR04 an idle snapshot issues a valid token without a busy field",
              healthy.available && host["generation"] as? Int == 7 && host["token"] is String &&
              epoch.accepts(host["upgrade_token"] as? String ?? "", now: now) && host["active"] is NSNull &&
              host["app_step_wanted"] is NSNull && host["snapshot_busy"] == nil)
        let blocked = status(blocked: true).host
        check("SHR05 blocked issuance still reports the generation without inferring contention",
              blocked["generation"] as? Int == 7 && blocked["token"] is String &&
              blocked["upgrade_token"] is NSNull && blocked["snapshot_busy"] == nil)
        let healthyPhone = healthy.phone
        check("SHR06 phone success stays on the original schema",
              healthyPhone?.member("generation") == .integer(7) && healthyPhone?.member("snapshot_busy") == nil &&
              healthyPhone?.member("upgrade_token")?.stringValue != nil)

        do {
            // Hold the exact read path across independent opens, including
            // the runner's ordinary enrollment check on the isolated root.
            let first = try UpgradeIntentStore.SnapshotReader(store)
            let one = try first.snapshot(now: now)
            let second = status()
            check("SHR07 overlapping status and snapshot readers agree on the idle generation",
                  one.epoch.seed == epoch.seed && one.records.isEmpty && second.available &&
                  second.snapshot?.epoch.seed == one.epoch.seed && second.host["snapshot_busy"] == nil)
            check("SHR08 runner enrollment can read alongside a status reader", (try? SoloPublication.checkEnrollment()) != nil)
            var entered = false
            check("SHR09 the remaining reader alone excludes an arbitrary withFiles callback",
                  busy { try store.withFiles { _ in entered = true } } && !entered)
            check("SHR10 initialization and wipe access still require an exclusive lock",
                  busy { try store.withFiles(create: true) { _ in entered = true } } &&
                  busy { try store.withFiles(create: true, wiping: true) { _ in entered = true } } && !entered)
            check("SHR11 lookup with durability confirmation also requires exclusive access",
                  busy { _ = try store.lookup(now: now, id: old.id) })
            check("SHR12 the first descriptor still sees the unpruned store",
                  try first.snapshot(now: now).records.isEmpty && contents() == before)
        }

        try store.withFiles { _ in
            guard case .busy = store.read(now: now) else { throw ExtrasRunner.Failure.invalid }
            let busyStatus = status()
            var fields = busyStatus.host
            let payload = try wire(fields)
            check("SHR13 a writer produces a true boolean busy signal with all authority fields null",
                  !busyStatus.available && payload.member("snapshot_busy") == .bool(true) &&
                  nulls.allSatisfy { payload.member($0) == .null })
            fields.removeValue(forKey: "snapshot_busy")
            check("SHR14 ignoring the optional field gives the old unavailable host response",
                  try wire(fields) == unavailable)
            check("SHR15 contention leaves phone status unchanged", busyStatus.phone == phone)
            check("SHR16 a writer still refuses enrollment and another writer",
                  busy { try SoloPublication.checkEnrollment() } && busy { try store.withFiles { _ in } })
        }
        check("SHR17 releasing the writer restores reads without pruning or rewriting files",
              try status().available && contents() == before)

        let active = UpgradeIntent(id: String(repeating: "b", count: 32), generation: 7, now: now,
                                   selection: UpgradeSelection(pending: true), authority: .terminal)
        try store.withFiles { try $0.save(active) }
        let pending = status().host
        check("SHR18 an actual pending intent is visible and distinct from contention",
              (pending["active"] as? [String: Any])?["id"] as? String == active.id && pending["snapshot_busy"] == nil)
        let wipe = folder.appendingPathComponent("pending-wipe")
        let marker = Data(#"{"old_generation":7,"new_generation":8,"phone_commit":"unknown","no_phone_files":true,"prior_pairings":"absent"}"#.utf8)
        try marker.write(to: wipe)
        check("SHR19 pending wipe stays unknown and unresolved", try unknown() && Data(contentsOf: wipe) == marker)
        try fm.removeItem(at: wipe)
        try Data("bad".utf8).write(to: generation)
        check("SHR20 malformed generation is unknown", try unknown())
        try fm.removeItem(at: generation)
        check("SHR21 missing generation is never initialized", try unknown() && !fm.fileExists(atPath: generation.path))
        var previous = epoch
        previous.generation -= 1
        try JSONEncoder().encode(previous).write(to: generation)
        check("SHR22 records from a future generation fail validation", try unknown())
        try JSONEncoder().encode(epoch).write(to: generation)
        let bogus = intents.appendingPathComponent("unexpected")
        try Data().write(to: bogus)
        check("SHR23 a foreign record name is refused in place", try unknown() && fm.fileExists(atPath: bogus.path))
        try fm.removeItem(at: bogus)
        let moved = folder.appendingPathComponent("former")
        try fm.moveItem(at: intents, to: moved)
        check("SHR24 a missing record directory is never recreated", try unknown() && !fm.fileExists(atPath: intents.path))
        try fm.createSymbolicLink(at: intents, withDestinationURL: moved)
        check("SHR25 a linked record directory stays unknown", try unknown())
        try fm.removeItem(at: intents)
        try fm.moveItem(at: moved, to: intents)
        do {
            let pinned = try UpgradeIntentStore.SnapshotReader(store)
            try fm.moveItem(at: lock, to: moved)
            try Data().write(to: lock)
            check("SHR26 a descriptor cannot vouch for a replacement lock",
                  (try? pinned.snapshot(now: now)) == nil)
            try fm.removeItem(at: lock)
        }
        check("SHR27 a missing lock remains missing", try unknown() && !fm.fileExists(atPath: lock.path))
        try fm.createSymbolicLink(at: lock, withDestinationURL: moved)
        check("SHR28 a symlink to the original lock is refused", try unknown())
        try fm.removeItem(at: lock)
        try fm.linkItem(at: moved, to: lock)
        check("SHR29 a multiply linked lock is refused", try unknown())
        try fm.removeItem(at: moved)
        check("SHR30 valid evidence is read afresh after repair", status().snapshot?.active?.id == active.id)
    }

    private func sharedProcessReads() throws {
        // Only issue nonblocking probes while the other thread holds a lock.
        func during(_ lock: HostContext.LaunchLock, writing: Bool, probe: () -> Bool) -> Bool {
            let ready = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                if writing { lock.write() } else { lock.read() }
                ready.signal()
                release.wait()
                lock.unlock()
                finished.signal()
            }
            ready.wait()
            let observed = probe()
            release.signal()
            finished.wait()
            return observed
        }

        let activityLock = HostContext.LaunchLock()
        let activity = DirectoryActivity(lock: activityLock)
        func update(_ polling: Bool, _ working: Bool) {
            let body: @MainActor () -> Void = { activity.update(polling: polling, working: working) }
            if Thread.isMainThread { MainActor.assumeIsolated(body) }
            else { DispatchQueue.main.sync { MainActor.assumeIsolated(body) } }
        }
        check("SHR31 unknown activity does not admit", !activity.admitted && activity.current() == .unknown)
        update(true, false)
        check("SHR32 activity readers share a free observation", during(activityLock, writing: false) {
            activity.admitted && activity.current() == .free
        })
        check("SHR33 an activity writer leaves both observations inconclusive", during(activityLock, writing: true) {
            !activity.admitted && activity.current() == .unknown
        })
        update(true, true)
        check("SHR34 work is visible after the writer leaves", activity.admitted && activity.current() == .working)
        update(false, false)
        check("SHR35 stopping polling withdraws activity", !activity.admitted && activity.current() == .unknown)

        let workLock = HostContext.LaunchLock()
        let work = UpgradeWork(lock: workLock)
        check("SHR36 a second reader can establish the initial solo revision", during(workLock, writing: false) {
            work.soloRevision == 0
        })
        check("SHR37 a work writer cannot attest to solo state", during(workLock, writing: true) {
            work.soloRevision == nil
        })
        work.changed()
        check("SHR38 ordinary work changes only the work generation",
              work.revision == 1 && !work.participating && work.soloRevision == 0)
        work.joinMachine(.init(root: root.appendingPathComponent("work-clock")))
        check("SHR39 a joined clock never grants a solo revision",
              work.participating && work.revision == 2 && work.soloRevision == nil)
        work.undoFirstJoin()
        check("SHR40 undo exposes a new solo revision", !work.participating && work.soloRevision == 2 && work.revision == 3)

        let lease = try InstanceLease.acquire(label: "reader", plainFileOnly: true).get()
        do {
            defer { lease.release() }
            check("SHR41 both verification modes accept the current private descriptor",
                  lease.verifiesOwner(nonblocking: true) && lease.verifiesOwner() && InstanceLease.verifiedLocalOwner)
            let file = InstanceLease.lockURL
            let original = file.appendingPathExtension("original")
            let bytes = try Data(contentsOf: file)
            try FileManager.default.moveItem(at: file, to: original)
            try PrivateStorage.writeAtomically(bytes, to: file)
            check("SHR42 identical owner bytes on another inode cannot establish ownership",
                  !lease.verifiesOwner(nonblocking: true) && !InstanceLease.verifiedLocalOwner)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: original, to: file)
            check("SHR43 the original held descriptor verifies again", lease.verifiesOwner(nonblocking: true))
        }
        check("SHR44 release invalidates ownership", !lease.verifiesOwner(nonblocking: true) &&
              !InstanceLease.isHeldInThisProcess && !InstanceLease.verifiedLocalOwner)
        let next = try InstanceLease.acquire(label: "reader", plainFileOnly: true).get()
        defer { next.release() }
        check("SHR45 reacquisition cannot revive the old object",
              next.verifiesOwner(nonblocking: true) && !lease.verifiesOwner(nonblocking: true))
        sharedReports()
    }

    private func sharedReports() {
        let parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        var host = HostContext.State()
        host.adopted = true
        host.headless = true
        host.hostValue = "mac-app/1"
        host.instanceID = String(repeating: "c", count: 32)
        host.features = ["unified_updates", "runner_v1"]
        host.parent = parent
        HostContext.setForTesting(host)
        defer { HostContext.setForTesting(nil) }

        // Pause only the first synthetic parent probe inside view(). A
        // directory check has to validate the same report independently.
        let first = DispatchSemaphore(value: 0)
        first.signal()
        let ready = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let result = S3Box<Bool>()
        let receiver = HostUpdates(currentParent: {
            if first.wait(timeout: .now()) == .success {
                ready.signal()
                release.wait()
            }
            return parent
        })
        let report = HostReport(generation: 7, adoption_id: String(repeating: "d", count: 32), launch: .current,
                                updater: "ok", host_api_max: 1,
                                app: .init(version: "1", sequence: 1, offer: nil, checked_at: nil, check: "none"),
                                steps: [], notices_acked: [])
        let instant = ContinuousClock.now
        receiver.record(report, now: 100, instant: instant)
        Thread.detachNewThread {
            result.v = receiver.view(generation: 7, instant: instant).managed
            ready.signal() // Also release the fixture if the probe was skipped.
            finished.signal()
        }
        ready.wait()
        let overlap = result.v == nil && receiver.managesDirectory(host)
        release.signal()
        finished.wait()
        check("SHR46 directory management coexists with a matching report view", overlap && result.v == true)
        var wrong = host
        wrong.image += 1
        check("SHR47 a different launch or generation still fails",
              !receiver.managesDirectory(wrong) && !receiver.view(generation: 8, instant: instant).managed)
        check("SHR48 the freshness boundary remains exclusive",
              !receiver.view(generation: 7, instant: instant.advanced(by: .seconds(86_400))).managed)
        receiver.invalidate()
        check("SHR49 invalidation withdraws the report for both readers",
              !receiver.managesDirectory(host) && !receiver.current.managed)
    }
}
