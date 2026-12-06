import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `briglia __macapp-detect chrome|libreoffice [--fresh]`: the detection
/// result as JSON (diagnostics, launchers and skills later). Reads only.
struct MacAppDetectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__macapp-detect",
        abstract: "Internal: find the verified official app (macOS).",
        shouldDisplay: false
    )

    @Argument var app: String
    @Flag(name: .long) var fresh = false

    func run() throws {
        guard let id = MacAppID(rawValue: app) else {
            FileHandle.standardError.write(Data("unknown app \(app) (chrome or libreoffice)\n".utf8))
            throw ExitCode(64)
        }
        if fresh { MacAppDetector.invalidate(id) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        print(String(decoding: try enc.encode(MacAppDetector.cached(id)), as: UTF8.self))
    }
}

/// `briglia __macapp-install chrome|libreoffice [--retry]`: the explicit
/// terminal install of an official app (plan §6.4 path b, §26.3), in the
/// foreground: the chat line is printed instead, then one JSON result.
/// Exit 0 = installed or already present; 1 = failed; 2 = cancelled.
struct MacAppInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__macapp-install",
        abstract: "Internal: install the official app when it is missing (macOS).",
        shouldDisplay: false
    )

    @Argument var app: String
    @Flag(name: .long) var retry = false

    func run() throws {
        #if os(macOS)
        guard let id = MacAppID(rawValue: app) else {
            FileHandle.standardError.write(Data("unknown app \(app) (chrome or libreoffice)\n".utf8))
            throw ExitCode(64)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let r = MacAppInstaller.install(id, retryRefusal: retry, onAnnounce: { print(MacAppInstallText.announcement(id)) },
                                        onProgress: { p in
                                            let pct = p.total > 0 ? " \(p.bytes * 100 / p.total)%" : ""
                                            FileHandle.standardError.write(Data("\(p.phase)\(pct)\n".utf8))
                                        })
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try enc.encode(r), as: UTF8.self))
        if let notice = r.refusalNotice { print(notice) }
        switch r.outcome {
        case .installed, .alreadyPresent: return
        case .failed: throw ExitCode(1)
        case .cancelled: throw ExitCode(2)
        }
        #else
        print(#"{"outcome":"failed","app":"\#(app)","reason":"macos_only"}"#)
        throw ExitCode(1)
        #endif
    }
}

/// `briglia __html-pdf <in.html> <out.pdf> [--paper a4|letter]`: prints local
/// HTML to PDF with the network off (plan §31.4): Briglia's pinned
/// `chrome-headless-shell` pack; on macOS Apple WebKit when the pack cannot be
/// used (§27). One JSON object on stdout carrying the engine, its version,
/// the limitations and, for WebKit, the reason. Exit 0 = PDF written;
/// 1 = structured failure.
struct HTMLPDFCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__html-pdf",
        abstract: "Internal: print local HTML to PDF with the network off.",
        shouldDisplay: false
    )

    @Argument var input: String
    @Argument var output: String
    @Option(name: .long) var paper = "a4"

    func run() throws {
        func abs(_ p: String) -> URL {
            URL(fileURLWithPath: p, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        }
        // Cancellation (round-1 review, P2): TERM/INT/HUP stop the engine's
        // process group and reap it, the print copy and the run folder are
        // removed and the pack lease is released before this exits 128+sig.
        let caught = HTMLPDFCancellation.install()
        let result = HTMLPDFRender.render(input: abs(input), output: abs(output), paper: paper.lowercased())
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        print(String(decoding: try enc.encode(result), as: UTF8.self))
        if let sig = caught.received { throw ExitCode(128 + sig) }
        if !result.ok { throw ExitCode(1) }
    }
}

/// `briglia __html-pdf-matrix [--json <file>]`: the full network-off matrix
/// of the installed headless shell on this machine (plan §31.5). Pin
/// acceptance (CI) and the M5a gate run it. Exit 0 only when every control
/// fired and production stayed silent everywhere.
struct HTMLPDFMatrixCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__html-pdf-matrix",
        abstract: "Internal: run the headless shell's network-off matrix.",
        shouldDisplay: false
    )

    @Option(name: .long) var json: String?
    /// Print the committed specification instead (configIds of the three
    /// platforms and the case list) for `packs/isolation/chrome-headless-shell.json`.
    @Flag(name: .long) var spec = false

    static func specObject() -> [String: Any] {
        ["configIds": Dictionary(uniqueKeysWithValues: PackPlatform.allCases.map { ($0.rawValue, HeadlessShellPDF.configId(for: $0)) }),
         "cases": HTMLPDFMatrix.caseSpec]
    }

    func run() throws {
        if spec {
            let d = try JSONSerialization.data(withJSONObject: Self.specObject(), options: [.sortedKeys, .prettyPrinted])
            print(String(decoding: d, as: UTF8.self))
            return
        }
        let table = PackPinTable.compiled
        guard let platform = table.platform else { print("unsupported platform"); throw ExitCode(1) }
        let (state, lease) = HTMLPDFRender.packFacts(table: table, askOwner: false)
        defer { lease?.release() }
        guard case .ready(let e) = state else {
            print("the headless shell is not ready: \(state) (install it with: briglia toolchain install \(HeadlessShellPDF.pack))")
            throw ExitCode(1)
        }
        guard HTMLPDFMatrix.leaseIsCurrentPin(generation: e.generation, version: e.version, digest: e.digest) else {
            print("the leased headless shell (\(e.generation)) is not the current pin \(e.version): the matrix measures only the exact pin a release ships (plan §34.3)")
            throw ExitCode(1)
        }
        let rec = HTMLPDFMatrix.run(e, platform: platform.rawValue, log: { print($0) })
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(rec)
        if let json { try data.write(to: URL(fileURLWithPath: json)) } else { print(String(decoding: data, as: UTF8.self)) }
        print(rec.passed ? "MATRIX PASSED (\(rec.cases.count) rows)" : "MATRIX FAILED")
        if !rec.passed { throw ExitCode(1) }
    }
}

/// `briglia __webkit-matrix [--fresh]`: the local WebKit isolation matrix
/// for this machine (§27.3, §29) as JSON; `--fresh` ignores a cached record.
/// Needs a GUI login session. Also what the proven-list CI job runs.
struct WebKitMatrixCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__webkit-matrix",
        abstract: "Internal: run the WebKit network-off matrix (macOS).",
        shouldDisplay: false
    )

    @Flag(name: .long) var fresh = false

    func run() throws {
        #if os(macOS)
        if fresh { try? PackFS.unlinkFile(WebKitMatrix.recordURL) }
        let r = WebKitMatrix.localAdmission(build: WebKitIsolation.build, helper: HTMLPDFRender.selfExecutable)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        if let rec = try? PackFS.readJSON(WebKitMatrixRecord.self, WebKitMatrix.recordURL) {
            print(String(decoding: try enc.encode(rec), as: UTF8.self))
        }
        print(r.admitted ? "ADMITTED: \(r.why)" : "NOT ADMITTED: \(r.why)")
        if !r.admitted { throw ExitCode(1) }
        #else
        print("macOS only"); throw ExitCode(1)
        #endif
    }
}

/// The signals that cancel an HTML→PDF render, as dispatch sources (the
/// default actions are ignored so the cleanup runs).
final class HTMLPDFCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var caughtSignal: Int32?
    private var sources: [DispatchSourceSignal] = []
    var received: Int32? { lock.lock(); defer { lock.unlock() }; return caughtSignal }

    static func install() -> HTMLPDFCancellation {
        let c = HTMLPDFCancellation()
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            htmlPDFIgnoreSignal(sig)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            src.setEventHandler { [weak c] in
                c?.lock.lock(); if c?.caughtSignal == nil { c?.caughtSignal = sig }; c?.lock.unlock()
                GroupProcess.cancelRequested = true
            }
            src.resume()
            c.sources.append(src)
        }
        return c
    }
}

private func htmlPDFIgnoreSignal(_ sig: Int32) { signal(sig, SIG_IGN) }

