import ArgumentParser
import Foundation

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

/// `briglia __html-pdf <in.html> <out.pdf> [--paper a4|letter]`: prints local
/// HTML to PDF with the network off (macOS: Chrome when admitted, else the
/// WebKit fallback, plan §26.4, §27). One JSON object on stdout carrying the
/// engine, its version and, for WebKit, the reason and the limitations.
/// Exit 0 = PDF written; 1 = structured failure.
struct HTMLPDFCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__html-pdf",
        abstract: "Internal: print local HTML to PDF with the network off (macOS).",
        shouldDisplay: false
    )

    @Argument var input: String
    @Argument var output: String
    @Option(name: .long) var paper = "a4"

    func run() throws {
        #if os(macOS)
        func abs(_ p: String) -> URL {
            URL(fileURLWithPath: p, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        }
        let result = HTMLPDFRender.render(input: abs(input), output: abs(output), paper: paper.lowercased())
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        print(String(decoding: try enc.encode(result), as: UTF8.self))
        if !result.ok { throw ExitCode(1) }
        #else
        print(#"{"ok":false,"error":"render_unavailable","cause":"macos_only"}"#)
        throw ExitCode(1)
        #endif
    }
}
