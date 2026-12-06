import Foundation

// MARK: - Briglia's fonts for LibreOffice (plan §4.8, §32.5)
//
// macOS: `profile/user/fonts` links to the fonts generation. Linux: the
// fonts pack's `fonts.conf` names its folder relatively (`<dir
// prefix="relative">.</dir>`); fontconfig 2.13 (Ubuntu 22.04) resolves that
// against the current folder instead of the file, so LibreOffice never saw
// Inter and wrote fontconfig's `.uuid` into its output folder (found in the
// M5b Linux runs). Each run therefore gets its own copy of the file with the
// generation's absolute path.

enum OfficeFonts {
    static let relativeDir = #"<dir prefix="relative">.</dir>"#

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The pack's text with its folder made absolute; nil when the text has
    /// no relative folder line (then the original file is used as it is).
    static func absolutized(_ text: String, fontsDir: String) -> String? {
        guard text.contains(relativeDir) else { return nil }
        return text.replacingOccurrences(of: relativeDir, with: "<dir>\(xmlEscape(fontsDir))</dir>")
    }

    /// Environment overrides for one run: `FONTCONFIG_FILE` names the run's
    /// own absolute copy when the engine uses the fonts pack's file.
    static func prepare(_ engine: OfficeEngine, run: OfficeRunFolder) -> [String: String] {
        guard let conf = engine.env["FONTCONFIG_FILE"], let data = FileManager.default.contents(atPath: conf),
              let text = String(data: data, encoding: .utf8),
              let abs = absolutized(text, fontsDir: (conf as NSString).deletingLastPathComponent) else { return [:] }
        let mine = run.dir.appendingPathComponent("fonts.conf")
        guard FileManager.default.createFile(atPath: mine.path, contents: Data(abs.utf8), attributes: [.posixPermissions: 0o600]) else { return [:] }
        return ["FONTCONFIG_FILE": mine.path]
    }
}
