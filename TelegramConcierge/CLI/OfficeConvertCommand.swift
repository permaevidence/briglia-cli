import ArgumentParser
import Foundation

/// `briglia __office-convert <input> <output> [--to <format>]` (private
/// toolchain plan §32.5): one LibreOffice conversion with Briglia's run
/// hygiene; one JSON object on stdout; exit 0, 1 (structured failure) or
/// 130 (cancelled).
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
        if !r.ok { throw ExitCode(1) }
    }
}
