import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The coordinator side (plan §4.1 item 1, §5.1 dependsOn, §6.4)
//
// The running assistant's PackOwner and the explicit terminal install (M1c)
// call `ensure`: dependencies first (a lock is never held while a dependency
// installs), then one `__pack-supervise` child per pack. The child gets the
// request on its stdin, and the coordinator keeps that pipe open for the
// child's whole life: if the coordinator dies, the child reads EOF and
// cancels. Cancelling from elsewhere (`remove`, the menu) goes through the
// cancel handshake, never through this process.

enum PackInstaller {
    static var selfPath: String {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
    }

    /// Dependencies (depth-first, each once, transitively: a ready
    /// dependency's own dependencies are ensured too), then the pack itself.
    /// `shouldStop` is asked before every supervisor starts (an owner job
    /// cancelled by `remove`, round-1 review R2).
    static func ensure(_ id: String, table: PackPinTable, hints: [PackAddressHint] = [], retryRefusal: Bool = false,
                       binary: String? = nil, environment: [String: String]? = nil, shouldStop: () -> Bool = { false },
                       hooks: LaunchHooks = LaunchHooks(),
                       onProgress: ((String, PackProgressRecord) -> Void)? = nil) -> PackInstallResult {
        var path = Set<String>(), done = Set<String>()
        return ensure(id, table: table, hints: hints, retryRefusal: retryRefusal, binary: binary, environment: environment,
                      shouldStop: shouldStop, hooks: hooks, onProgress: onProgress, path: &path, done: &done)
    }

    /// What the owner hears around each supervisor launch: `willLaunch`
    /// right before it (selftests pause there), `launched` with a way to
    /// stop that supervisor (SIGTERM = its cancel), so a cancellation that
    /// lands between the stop check and the launch still ends it.
    struct LaunchHooks {
        var willLaunch: (String) -> Void = { _ in }
        var launched: (String, @escaping () -> Void) -> Void = { _, _ in }
    }

    // swiftlint:disable:next function_parameter_count
    private static func ensure(_ id: String, table: PackPinTable, hints: [PackAddressHint], retryRefusal: Bool, binary: String?,
                               environment: [String: String]?, shouldStop: () -> Bool, hooks: LaunchHooks,
                               onProgress: ((String, PackProgressRecord) -> Void)?,
                               path: inout Set<String>, done: inout Set<String>) -> PackInstallResult {
        guard let pin = table.pin(id) else {
            return PackInstallResult(outcome: .failed, pack: id, report: .make(id, step: .dependency, cause: .store_error, details: ["reason": "unknown pack"]))
        }
        guard path.insert(id).inserted else {
            return PackInstallResult(outcome: .failed, pack: id, report: .make(id, step: .dependency, cause: .dependency_failed, details: ["reason": "dependency cycle"]))
        }
        defer { path.remove(id) }
        for dep in pin.dependsOn where !done.contains(dep) {
            let r = ensure(dep, table: table, hints: hints, retryRefusal: false, binary: binary, environment: environment,
                           shouldStop: shouldStop, hooks: hooks, onProgress: onProgress, path: &path, done: &done)
            guard r.outcome == .installed || r.outcome == .alreadyComplete else {
                var rep = PackFailureReport.make(id, step: .dependency, cause: r.outcome == .cancelled ? .cancelled : .dependency_failed,
                                                 details: ["dependency": dep, "dependency_cause": r.report?.cause.rawValue ?? r.outcome.rawValue])
                rep.nextActions = ["briglia-toolchain status \(dep)", "briglia-toolchain fix \(dep)"]
                // A dependency's refusal notice still reaches the owner (§7.3).
                return PackInstallResult(outcome: r.outcome == .cancelled ? .cancelled : .failed, pack: id, report: rep,
                                         refusalNotice: r.refusalNotice)
            }
            done.insert(dep)
        }
        switch PackStore.isReady(id, table: table) {
        case .ready(let sel, _) where !sel.viaPrevious:
            return PackInstallResult(outcome: .alreadyComplete, pack: id, generation: sel.gen.generation)
        case .distroReady:
            return PackInstallResult(outcome: .alreadyComplete, pack: id)
        case .distroMissing(let tools):
            return PackInstallResult(outcome: .failed, pack: id, report: .make(id, step: .dependency, cause: .missing_system_tool,
                                                                               details: ["missing": tools.joined(separator: " ")],
                                                                               userAction: "Install \(tools.joined(separator: ", ")) with this computer's package manager (sudo)."))
        default: break
        }
        guard let platform = table.platform, pin.platform(platform)?.provider == .private else {
            return PackInstallResult(outcome: .failed, pack: id, report: .make(id, step: .dependency, cause: .store_error,
                                                                               details: ["reason": "not a private pack on this platform"]))
        }
        if shouldStop() {
            return PackInstallResult(outcome: .cancelled, pack: id, report: .make(id, step: .download, cause: .cancelled,
                                                                                  details: ["reason": "the install was cancelled before it started"]))
        }
        hooks.willLaunch(id)
        return install(id, table: table, hints: hints, retryRefusal: retryRefusal, binary: binary, environment: environment,
                       launched: { hooks.launched(id, $0) }, onProgress: onProgress.map { cb in { cb(id, $0) } })
    }

    /// One supervisor child for one pack; blocks until it reports.
    static func install(_ id: String, table: PackPinTable, hints: [PackAddressHint] = [], retryRefusal: Bool = false,
                        repair: Bool = false, binary: String? = nil, environment: [String: String]? = nil,
                        launched: ((@escaping () -> Void) -> Void)? = nil,
                        onProgress: ((PackProgressRecord) -> Void)? = nil) -> PackInstallResult {
        func failed(_ why: String) -> PackInstallResult {
            PackInstallResult(outcome: .failed, pack: id, report: .make(id, step: .download, cause: .store_error, details: ["reason": why]))
        }
        let req = PackInstallRequest(pack: id, pinsDigest: table.digest, hints: hints, retryRefusal: retryRefusal, repair: repair)
        guard var line = try? JSONEncoder().encode(req) else { return failed("could not encode the request") }
        line.append(0x0a)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary ?? selfPath)
        p.arguments = ["__pack-supervise"]
        if let environment { p.environment = environment }
        let input = Pipe(), output = Pipe()
        // Only this process may hold the write end: its death is the EOF.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(output.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return failed("could not start the installer: \(error.localizedDescription)") }
        try? input.fileHandleForWriting.write(contentsOf: line)
        // The stop closes this end of the supervisor's stdin: EOF is its
        // durable cancel (read whenever its parent watcher starts, however
        // early or late that is; a signal could be lost while it starts up,
        // round-3 review R2). Closed once, by whichever path comes first.
        let stdinEnd = PackOnceCloser(input.fileHandleForWriting)
        launched? { stdinEnd.close() }
        var result: PackInstallResult?
        var pending = Data()
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let nl = pending.firstIndex(of: 0x0a) {
                let l = pending[pending.startIndex..<nl]
                pending = Data(pending[(nl + 1)...])
                if l.starts(with: Data("RESULT ".utf8)) {
                    result = try? JSONDecoder().decode(PackInstallResult.self, from: Data(l.dropFirst(7)))
                } else if l.starts(with: Data("PROGRESS ".utf8)), let pr = try? dec.decode(PackProgressRecord.self, from: Data(l.dropFirst(9))) {
                    onProgress?(pr)
                }
            }
        }
        p.waitUntilExit()
        stdinEnd.close()
        return result ?? failed("the installer ended without a result (exit \(p.terminationStatus)); the next install recovers its leftovers")
    }
}

/// Closes a pipe end exactly once, from any thread.
final class PackOnceCloser: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    init(_ h: FileHandle) { handle = h }
    func close() {
        lock.lock(); let h = handle; handle = nil; lock.unlock()
        try? h?.close()
    }
}
