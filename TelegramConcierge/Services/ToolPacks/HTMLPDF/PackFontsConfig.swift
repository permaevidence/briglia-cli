import Foundation

// MARK: - An absolute fonts.conf for the Chromium consumers (Linux)
//
// The fonts pack's own `fonts.conf` names the font folder with
// `<dir prefix="relative">.</dir>`. fontconfig before 2.13.9x (Ubuntu 22.04
// ships 2.13.1) resolves that against the CURRENT folder, not the file's, so
// a consumer started elsewhere (the headless shell in its run folder, the
// Browse server in its scratch folder) never finds Inter (found by M5b,
// 2026-12-05). The headless shell and the Linux Browse fallback therefore get
// a copy whose pack folder is absolute; the rest of the text is unchanged.

enum PackFontsConfig {
    static let relativeDir = #"<dir prefix="relative">.</dir>"#

    /// The pack's text with its relative folder made absolute, or nil when
    /// the text does not carry exactly one relative folder.
    static func absoluteText(packText: String, fontsDir: String) -> String? {
        guard packText.components(separatedBy: relativeDir).count == 2 else { return nil }
        return packText.replacingOccurrences(of: relativeDir, with: "<dir>\(xmlEscaped(fontsDir))</dir>")
    }

    static func xmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// Writes `<folder>/fonts.conf` (0600) for the pack's `fonts.conf` at
    /// `packConf`; returns its path, or the pack file itself when it cannot
    /// be rewritten (the consumer then behaves as before).
    static func write(packConf: String, into folder: URL, name: String = "fonts.conf") -> String {
        let fontsDir = (packConf as NSString).deletingLastPathComponent
        guard let text = try? String(contentsOfFile: packConf, encoding: .utf8),
              let abs = absoluteText(packText: text, fontsDir: fontsDir) else { return packConf }
        let out = folder.appendingPathComponent(name)
        do {
            try PrivateStorage.ensureDirectory(folder)
            try PrivateStorage.writeAtomically(Data(abs.utf8), to: out, mode: 0o600)
        } catch { return packConf }
        return out.path
    }
}
