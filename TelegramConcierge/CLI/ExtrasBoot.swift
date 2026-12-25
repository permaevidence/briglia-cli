import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

enum ExtrasBoot {
    /// An enabled Linux template belongs to systemd even during boot or
    /// its restart delay. Do not start a competing worker in that gap.
    static func serviceOwns(_ profile: String) -> Bool {
        #if os(Linux)
        let path = AssistantProfile.configBase().appendingPathComponent("systemd/user/default.target.wants")
            .appendingPathComponent(AgentServiceSupport.extraUnitName(profile)).path
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
        #else
        return false
        #endif
    }

    static func needed(paths: AssistantRegistry.Paths, isDefault: Bool, owner: HostContext.OwnerKind,
                       hostPresent: Bool, image: Int = 1, created: Bool = false,
                       service: (String) -> Bool = serviceOwns,
                       otherWindow: (AssistantRegistry.Paths) -> Bool = ExtrasRunner.otherWindow) -> Bool {
        guard isDefault, !hostPresent, owner == .terminalChat || owner == .terminalDaemon,
              let doc = ExtrasRunner.registry(paths),
              ExtrasRunner.enabled(doc).contains(where: { !service($0.name) }),
              // Without a name it may be one that is ending. The runner that
              // is started here waits for that, this assistant doesn't.
              !AssistantControl.supervisorRunning(paths)
                || (ExtrasRunner.holder(paths) == .unnamed && !otherWindow(paths)) else { return false }
        // An in-place restart replaces a running image. It is not a new
        // group On and must not undo an independent stop. A new assistant
        // starts from every image, and so does a runner that crashed.
        return image == 1 || created || crashed(paths, doc)
    }

    /// A runner that is stopped empties its ledger before it ends. One that
    /// crashed leaves its workers there.
    static func crashed(_ paths: AssistantRegistry.Paths, _ doc: AssistantRegistry.Document) -> Bool {
        guard let main = doc.record(AssistantProfile.defaultName)?.generation,
              let dir = try? ExtrasRunner.directory(paths), let slots = try? ExtrasRunner.workers(in: dir) else { return false }
        return slots.values.contains { $0.ticket.scope == ExtrasRunner.ownScope(main) && !$0.stop && !$0.cleanExit }
    }

    /// Assistants of our own runner that go on without it.
    static func orphaned(_ paths: AssistantRegistry.Paths) -> Bool {
        guard !AssistantControl.supervisorRunning(paths),
              let main = ExtrasRunner.registry(paths)?.record(AssistantProfile.defaultName)?.generation,
              let dir = try? ExtrasRunner.directory(paths), let slots = try? ExtrasRunner.workers(in: dir) else { return false }
        return slots.values.contains { $0.ticket.scope == ExtrasRunner.ownScope(main) && $0.worker?.gone == false }
    }

    /// Only a successfully admitted primary reaches this point. Detached
    /// runners and their workers survive a restart of that primary. It
    /// looks again while it runs (`watching`), only for a runner that
    /// crashed.
    ///
    /// Under the Mac app that runner is the app's. Our own one, from the
    /// time in Terminal, is asked to end when nobody works.
    static func reconcile(created: Bool = false, watching: Bool = false) {
        guard AssistantProfile.isDefault, MemberEntry.current?.held == true,
              InstanceLease.isHeldInThisProcess, !HostQuit.refusesReexec else { return }
        do {
            if HostContext.managesExtras { try makeWay(now: false) }
            else if needed(paths: .live, isDefault: true, owner: HostContext.ownerKind,
                           hostPresent: HostContext.hostVariablePresent, image: watching ? 2 : HostContext.image,
                           created: created) { try spawn() }
        } catch { print("Could not start the other assistants: \(error)") }
    }

    /// Our own runner is asked to end. If it crashed it is started again for
    /// that, because only it can end its assistants.
    static func makeWay(now: Bool) throws {
        if orphaned(.live) {
            try spawn()
            // The request names that runner, so it must be there first.
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while now, ExtrasRunner.own(.live) == nil {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw ExtrasRunner.Failure.incomplete }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        ExtrasRunner.Leave.ask(now: now)
    }

    private static func spawn() throws {
        // A simulated installation has a harness-owned set of upgrade
        // participants. Never detach processes from its temporary pair.
        if adaCLIVersion.hasSuffix("-dev"), ProcessInfo.processInfo.environment[ReleaseSequence.testKey] == "1" { return }
        try AssistantControl.spawnSupervisor(registryPaths: .live)
    }

    /// Whether the Mac app looks after every assistant on this computer. Its
    /// helper runs for as long as the app is used, saves On and Off for this
    /// installation and has asked for the other assistants; "Stop using the
    /// app" ends it. App 0.1.5 never asks and starts none of them. A first
    /// assistant that somebody else started is not the app's.
    enum App { case none, on, off }

    static func app(helpers: [Int32], saved: Bool, first: UnleasedInstances.LockProbe, parent: () -> Int32?) -> App {
        guard saved, !helpers.isEmpty else { return .none }
        switch first {
        case .free: return .off
        case .held: return parent().map(helpers.contains) == true ? .on : .none
        case .unknown: return .none
        }
    }

    #if os(macOS)
    static func app() -> App {
        func process(_ pid: Int32) -> proc_bsdinfo? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
        }
        let root = UpgradeIntentStore.live.root
        var asked = stat()
        guard lstat(MachinePaths.sharedRoot().appendingPathComponent("extras-api.lock").path, &asked) == 0 else { return .none }
        let helpers = (SupervisorScan.ownProcesses() ?? []).filter { $0.name == "BrigliaHost" }.map(\.pid).filter {
            process($0).map { $0.pbi_start_tvsec <= UInt64(asked.st_mtimespec.tv_sec) } == true
        }
        var saved = false
        if !helpers.isEmpty, let host = try? UpgradeFiles.folder(root.appendingPathComponent("host"), create: false) {
            saved = HostIntent.decode(host.read(HostFiles.intent.lastPathComponent)).value != nil
        }
        return app(helpers: helpers, saved: saved, first: UnleasedInstances.probe(root)) {
            UnleasedInstances.holderPid(root).flatMap(process).map { Int32($0.pbi_ppid) }
        }
    }
    #endif

    /// Keep a detached runner on the installed pair across an upgrade
    /// that changed paths. Never execute a path from an unchecked record.
    static func executable(fallback: URL) throws -> URL {
        let paths = UpgradeBarrier.Paths.live
        guard UpgradeBarrier.current(paths)?.isActive != true else { throw ExtrasRunner.Failure.busy }
        if case .value(let record) = UpgradeBarrier.readFile(paths.installed, as: UpgradeBarrier.Installed.self),
           record.sequence > ReleaseSequence.compiled {
            let url = URL(fileURLWithPath: record.executable)
            guard UpgradeBarrier.validatedInstalled(paths, executable: url) != nil else {
                throw ExtrasRunner.Failure.unavailable
            }
            return url
        }
        return fallback
    }

    /// Resolve under upgrade admission, before taking the host's intent
    /// lock. A detached supervisor can outlive an installation change.
    struct WorkerImage {
        let url: URL
        let placement: ProfileFileLock
        let identity: HostDir.FileIdentity

        // A surviving supervisor may follow a validated upgrade. At the
        // same sequence it must still run this exact image.
        static func accepts(_ record: UpgradeBarrier.Installed, running: () -> Bool) -> Bool {
            record.sequence > ReleaseSequence.compiled ||
                (record.sequence == ReleaseSequence.compiled && record.version == adaCLIVersion && running())
        }

        init() throws {
            let paths = UpgradeBarrier.Paths.live
            let binary = try ExtrasBoot.executable(fallback: UpgradeService.executableURL)
            guard case .acquired(let lock) = UpgradeFiles.holdInstallation(in: binary.deletingLastPathComponent())
            else { throw ExtrasRunner.Failure.busy }
            placement = lock
            url = binary
            var file = stat()
            guard lstat(binary.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { throw ExtrasRunner.Failure.unavailable }
            identity = .init(file)
            switch UpgradeBarrier.recordOfRunning(paths) {
            case .malformed: throw ExtrasRunner.Failure.unavailable
            case .absent:
                guard binary == UpgradeService.executableURL, ResponderIdentity.compute() != nil
                else { throw ExtrasRunner.Failure.stale }
            case .value(let record):
                guard Self.accepts(record, running: {
                    binary == UpgradeService.executableURL && ResponderIdentity.compute() != nil
                }),
                      UpgradeBarrier.validatedInstalled(paths, executable: binary) == record
                else { throw ExtrasRunner.Failure.stale }
            }
            try verify()
        }

        func verify() throws {
            var file = stat()
            guard placement.verifyName(), lstat(url.path, &file) == 0, HostDir.FileIdentity(file) == identity
            else { throw ExtrasRunner.Failure.stale }
        }
    }
}
