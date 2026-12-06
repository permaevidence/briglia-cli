import Foundation

// MARK: - The toolchain variables of every agent shell (plan §33.4, §33.5 item 6)
//
// BRIGLIA_BIN: the running Briglia program, so a skill script reaches
// Briglia's own engines (`__html-pdf`, `__office-convert`) for this profile
// (BRIGLIA_PROFILE and the XDG variables are inherited as they are).
// BRIGLIA_FONTS_DIR: the folder of the selected `fonts` generation while that
// pack is usable here; otherwise removed, also when the assistant itself
// inherited a value. Neither is ever written into a skill's text.

extension BashTools {
    /// Seams for the selftest (nil = live).
    nonisolated(unsafe) static var toolchainBinaryForTesting: String?
    nonisolated(unsafe) static var fontsDirForTesting: (() -> String?)?

    static let brigliaBinKey = "BRIGLIA_BIN"
    static let fontsDirKey = "BRIGLIA_FONTS_DIR"

    static func applyToolchainEnv(_ env: inout [String: String]) {
        env[brigliaBinKey] = toolchainBinaryForTesting ?? PackInstaller.selfPath
        if let dir = (fontsDirForTesting ?? liveFontsDir)() {
            env[fontsDirKey] = dir
        } else {
            env.removeValue(forKey: fontsDirKey)
        }
    }

    /// The selected fonts generation when the pack is usable on this
    /// platform (the owner's readiness cache, at most 60 s old), else nil.
    static func liveFontsDir() -> String? {
        guard PackPlatform.current != nil else { return nil }
        if case .ready(_, let path) = PackOwner.shared.readiness("fonts") { return path }
        return nil
    }
}
