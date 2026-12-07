import ArgumentParser
import Foundation

/// `briglia __office-convert <input> <output> [--to <format>]` (private
/// toolchain plan §32.5): one LibreOffice conversion with Briglia's run
/// hygiene; one JSON object on stdout; exit 0, 75 (installing), 69 (engine
/// unavailable), 1 (other structured failure) or 130 (cancelled).
struct OfficeConvertCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__office-convert",
        abstract: "Internal: convert an Office document with LibreOffice (throw-away profile, bounded, checked output).",
        shouldDisplay: false
    )

    @Argument var input: String
    @Argument var output: String
    @Option(name: .customLong("to")) var format: String?

    func run() throws {
        func abs(_ p: String) -> URL {
            URL(fileURLWithPath: p, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        }
        let cancel = OfficeCancel()
        cancel.installHandlers()
        let r = OfficeConvert.convert(input: abs(input), output: abs(output), format: format, cancel: cancel)
        print(r.json)
        if r.error == "cancelled" { throw ExitCode(130) }
        // Plan §35.3: 75 = installing (try again), 69 = unavailable; other
        // structured failures 1.
        if r.error == "engine_installing" { throw ExitCode(75) }
        if r.error == "engine_unavailable" || r.error == "assistant_not_running" { throw ExitCode(69) }
        if !r.ok { throw ExitCode(1) }
    }
}
