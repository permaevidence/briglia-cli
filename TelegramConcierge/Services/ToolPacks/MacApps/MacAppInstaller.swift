import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The coordinator and the assistant's owner of app installs (§26.3, §6.4)
//
// Trigger: only a task that needs the app (the Browse fallback and HTML→PDF
// for Chrome; a document render step for LibreOffice). Never on a schedule,
// never at setup, never "to update".
//
// Within one assistant, `MacAppInstallOwner` runs at most one install per
// app and lets later needs join it. Across assistants (and across Briglia
// versions), the supervisor's install lock serialises them: the one that
// gets it first downloads, the others wait and then find the verified app.
// The chat line is sent exactly once, by the coordinator whose supervisor
// reaches its download (`ANNOUNCE`), never by one that only waited.
//
// The owner's announcer is the assistant's ordered owner-notice queue
// (`PackNoticeOutbox`), and child processes (`__html-pdf`; later the
// LibreOffice launcher) ask for an install over the app socket of §6.4
// (`macapp_request`, `MacAppInstallRequests`) (plan §30.9).

enum MacAppInstallText {
    static let chromeTermsURL = "https://www.google.com/chrome/terms/"

    /// §28.1: one line, no button, no click.
    static func announcement(_ app: MacAppID) -> String {
        switch app {
        case .chrome:
            return "Installing Google Chrome from Google to do this (about a minute). Chrome is Google software under Google's terms: \(chromeTermsURL)"
        case .libreoffice:
            return "Installing LibreOffice to convert this, about a minute."
        }
    }
}

enum MacAppInstaller {
    /// One supervisor child; blocks until it reports. `onAnnounce` runs once,
    /// before the download starts: the supervisor waits for this process's
    /// `ANNOUNCED` reply, written when `onAnnounce` has returned.
    static func install(_ app: MacAppID, retryRefusal: Bool = false, binary: String? = nil, environment: [String: String]? = nil,
                        onAnnounce: (() -> Void)? = nil, onProgress: ((PackProgressRecord) -> Void)? = nil) -> MacAppInstallResult {
        func failed(_ why: String) -> MacAppInstallResult {
            MacAppInstallResult(outcome: .failed, app: app.rawValue,
                                report: .make(app.rawValue, step: .download, cause: .store_error, details: ["reason": why]))
        }
        guard var line = try? JSONEncoder().encode(MacAppInstallRequest(app: app.rawValue, retryRefusal: retryRefusal)) else {
            return failed("could not encode the request")
        }
        line.append(0x0a)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary ?? PackInstaller.selfPath)
        p.arguments = ["__macapp-supervise"]
        if let environment { p.environment = environment }
        let input = Pipe(), output = Pipe()
        // Only this process holds the write end: its death is the EOF.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(output.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return failed("could not start the installer: \(error.localizedDescription)") }
        try? input.fileHandleForWriting.write(contentsOf: line)
        var result: MacAppInstallResult?
        var announced = false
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
                    result = try? JSONDecoder().decode(MacAppInstallResult.self, from: Data(l.dropFirst(7)))
                } else if l.starts(with: Data("ANNOUNCE ".utf8)) {
                    if !announced { announced = true; onAnnounce?() }
                    try? input.fileHandleForWriting.write(contentsOf: Data("ANNOUNCED\n".utf8))
                } else if l.starts(with: Data("PROGRESS ".utf8)), let pr = try? dec.decode(PackProgressRecord.self, from: Data(l.dropFirst(9))) {
                    onProgress?(pr)
                }
            }
        }
        p.waitUntilExit()
        try? input.fileHandleForWriting.close()
        MacAppDetector.invalidate(app)
        return result ?? failed("the installer ended without a result (exit \(p.terminationStatus)); the next install recovers its leftovers")
    }

    /// The plain-text line for a failed install (tool results, chat).
    static func describe(_ r: MacAppInstallResult) -> String {
        let name = MacAppID(rawValue: r.app).map { MacAppSpec.compiled($0).displayName } ?? r.app
        switch r.outcome {
        case .installed: return "\(name) \(r.version ?? "") was installed at \(r.path ?? "?")."
        case .alreadyPresent: return "\(name) \(r.version ?? "") is installed at \(r.path ?? "?")."
        case .cancelled: return "The \(name) installation was cancelled."
        case .failed:
            let cause = r.report?.cause.rawValue ?? "failed"
            return "\(name) could not be installed (\(cause))." + (r.report?.userAction.map { " " + $0 } ?? "")
        }
    }
}

/// The running assistant's single owner of app installs.
actor MacAppInstallOwner {
    static let shared = MacAppInstallOwner()

    typealias Announcer = @Sendable (String) async -> Void
    private var announcer: Announcer?
    private var inFlight: [MacAppID: Task<MacAppInstallResult, Never>] = [:]
    /// Install attempts started per app (plan §33.3 item 4): a background
    /// prefetch starts only if no attempt began since it was requested.
    private var attempts: [MacAppID: Int] = [:]

    /// The prefetch stamp of `app`: nil while an install runs (that install
    /// serves the request), else the number of attempts so far.
    func prefetchStamp(_ app: MacAppID) -> Int? {
        inFlight[app] == nil ? attempts[app, default: 0] : nil
    }

    /// Starts a background install only when no attempt began since `stamp`
    /// (checked and started in one actor step). Returns whether it started.
    func ensureIfNoAttempt(since stamp: Int, _ app: MacAppID) async -> Bool {
        guard inFlight[app] == nil, attempts[app, default: 0] == stamp else { return false }
        _ = await ensure(app, reason: "prefetch")
        return true
    }
    /// Development builds only (selftests): the binary and environment of
    /// the supervisor child.
    private var childBinary: String?
    private var childEnvironment: [String: String]?

    func setAnnouncer(_ a: Announcer?) { announcer = a }

    func setChildForSelftest(binary: String?, environment: [String: String]?) {
        guard PackSeams.isDev else { return }
        childBinary = binary; childEnvironment = environment
    }

    /// Starts (or joins) the install of `app` for a task that needs it.
    func ensure(_ app: MacAppID, reason: String) async -> MacAppInstallResult {
        #if os(macOS)
        if let running = inFlight[app] { return await running.value }
        if let sel = MacAppDetector.cached(app).selected {
            return MacAppInstallResult(outcome: .alreadyPresent, app: app.rawValue, path: sel.bundle, version: sel.version)
        }
        let announce = announcer
        let binary = childBinary, env = childEnvironment
        let text = MacAppInstallText.announcement(app)
        let task = Task.detached { () -> MacAppInstallResult in
            await withCheckedContinuation { (cont: CheckedContinuation<MacAppInstallResult, Never>) in
                Thread.detachNewThread {
                    // The chat line is sent before the download starts (the
                    // supervisor waits); at most 30 s, then it goes ahead.
                    let r = MacAppInstaller.install(app, binary: binary, environment: env, onAnnounce: {
                        guard let announce else { return }
                        let sent = DispatchSemaphore(value: 0)
                        Task { await announce(text); sent.signal() }
                        _ = sent.wait(timeout: .now() + 30)
                    })
                    // A refusal (§7.3) is told once, here, whoever asked.
                    if let notice = r.refusalNotice, let announce {
                        let sent = DispatchSemaphore(value: 0)
                        Task { await announce(notice); sent.signal() }
                        _ = sent.wait(timeout: .now() + 30)
                    }
                    cont.resume(returning: r)
                }
            }
        }
        inFlight[app] = task
        attempts[app, default: 0] += 1
        let r = await task.value
        inFlight[app] = nil
        DebugTelemetry.log(r.outcome == .failed ? .toolError : .toolStart, summary: "macapp install \(app.rawValue) (\(reason))",
                           detail: MacAppInstaller.describe(r), isError: r.outcome == .failed)
        return r
        #else
        return MacAppInstallResult(outcome: .failed, app: app.rawValue,
                                   report: .make(app.rawValue, step: .download, cause: .store_error, details: ["reason": "macOS only"]))
        #endif
    }
}

/// A child process of an assistant (`__html-pdf`; later the LibreOffice
/// launcher) asks that assistant to install an app: one `macapp_request`
/// over the profile's app socket (§6.4). Best effort: with no running
/// assistant nothing is asked, and the task goes on as §27 says.
enum MacAppInstallRequests {
    /// Development builds only (selftests): the assistant's side of a
    /// request, in place of `MacAppInstallOwner.ensure`.
    nonisolated(unsafe) static var startForTesting: ((MacAppID, String) -> Void)?

    @discardableResult
    static func post(_ app: MacAppID, reason: String) -> Bool {
        let reply = try? OwnerSocket.request(["type": "macapp_request", "app": app.rawValue, "reason": reason], timeout: 2)
        return reply?["state"] as? String == "started"
    }

    /// The running assistant's side: an app it knows starts (or joins) its
    /// install; anything else starts nothing.
    static func handle(_ o: [String: Any]) -> [String: Any] {
        guard let raw = o["app"] as? String, let app = MacAppID(rawValue: raw) else {
            return ["state": "failed", "error": "unknown app"]
        }
        let given = (o["reason"] as? String) ?? ""
        let reason = !given.isEmpty && given.count <= 32 && given.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
            ? given : "request"
        #if os(macOS)
        if PackSeams.isDev, let start = startForTesting {
            start(app, reason)
        } else {
            Task.detached { _ = await MacAppInstallOwner.shared.ensure(app, reason: reason) }
        }
        return ["state": "started", "app": app.rawValue]
        #else
        return ["state": "failed", "app": app.rawValue, "error": "macOS only"]
        #endif
    }
}
