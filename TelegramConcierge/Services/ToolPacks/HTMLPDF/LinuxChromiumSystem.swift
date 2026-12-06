import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Linux: Chromium's system libraries and the AppArmor profile (plan §31.7)
//
// No new sudo prompt: both join the existing Layer-1 step (D5, §4.4) the
// first time a Chromium need appears (a render or a Browse fallback). Until
// then a render is refused with the exact command. Detection never executes
// the engine: sonames are read from the dynamic linker's cache.
// Pure parts (package lists, profile text, attachment matching) are
// compiled everywhere so the selftests run on every platform.

enum LinuxChromiumSystem {
    /// Sonames the headless shell links (report B.3, both architectures);
    /// the check needs only these to be resolvable.
    static let headlessShellSonames = [
        "libnss3.so", "libnssutil3.so", "libnspr4.so", "libatk-1.0.so.0", "libatk-bridge-2.0.so.0", "libatspi.so.0",
        "libdbus-1.so.3", "libgbm.so.1", "libxkbcommon.so.0", "libXcomposite.so.1", "libXdamage.so.1", "libXfixes.so.3",
        "libXrandr.so.2", "libasound.so.2", "libX11.so.6", "libxcb.so.1", "libXext.so.6", "libexpat.so.1",
        "libglib-2.0.so.0", "libgobject-2.0.so.0", "libgio-2.0.so.0",
    ]
    /// The full Chromium (Browse fallback) adds cairo, pango, cups (M0 §7).
    static let chromiumSonames = headlessShellSonames + ["libcairo.so.2", "libpango-1.0.so.0", "libcups.so.2"]

    /// M0 §7's lists (a superset; also what the Browse pack needs). `t64`
    /// names on Debian 13 / Ubuntu 24.04 and later.
    static func packages(manager: String, t64: Bool) -> [String] {
        switch manager {
        case "dnf":
            return ["alsa-lib", "atk", "at-spi2-atk", "at-spi2-core", "cups-libs", "cairo", "dbus-libs", "libdrm", "mesa-libgbm", "nspr", "nss",
                    "pango", "libX11", "libxcb", "libXcomposite", "libXdamage", "libXext", "libXfixes", "libxkbcommon", "libXrandr", "fontconfig", "freetype"]
        case "pacman":
            return ["alsa-lib", "atk", "at-spi2-core", "libcups", "cairo", "dbus", "libdrm", "mesa", "nspr", "nss", "pango", "libx11", "libxcb",
                    "libxcomposite", "libxdamage", "libxext", "libxfixes", "libxkbcommon", "libxrandr", "fontconfig", "freetype2"]
        default:
            let s = t64 ? "t64" : ""
            return ["libasound2\(s)", "libatk-bridge2.0-0\(s)", "libatk1.0-0\(s)", "libatspi2.0-0\(s)", "libcups2\(s)", "libglib2.0-0\(s)",
                    "libcairo2", "libdbus-1-3", "libdrm2", "libgbm1", "libnspr4", "libnss3", "libpango-1.0-0", "libx11-6", "libxcb1",
                    "libxcomposite1", "libxdamage1", "libxext6", "libxfixes3", "libxkbcommon0", "libxrandr2", "libfontconfig1", "libfreetype6"]
        }
    }

    /// Names from `ldconfig -p` output (the text after the soname).
    static func parseLdconfig(_ text: String) -> Set<String> {
        var out = Set<String>()
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let first = t.split(separator: " ").first, first.contains(".so") else { continue }
            out.insert(String(first))
        }
        return out
    }

    /// The command a person runs (one line, exact).
    static func installLine(manager: String, t64: Bool) -> String {
        let args = LinuxPackageMap.installArgs(for: manager).joined(separator: " ")
        return "sudo \(manager) \(args) " + packages(manager: manager, t64: t64).joined(separator: " ")
    }

    // MARK: AppArmor (Ubuntu ≥ 23.10, report B.4)

    /// Characters AppArmor treats specially (globs, alternation, quoting,
    /// comments, separators): a root containing one gets no profile.
    static let specialCharacters = Set("*?[]{}^\"\\#,")

    enum ProfileProblem: Error, Equatable { case specialCharacter(String), notAbsolute }

    /// `/etc/apparmor.d/briglia-chromium-<uid>` (path-scoped, per uid; §31.7).
    static func profileText(root: String, uid: UInt32) -> Result<String, ProfileProblem> {
        guard root.hasPrefix("/") else { return .failure(.notAbsolute) }
        if let bad = root.first(where: { specialCharacters.contains($0) || $0.isNewline || ($0.asciiValue.map { $0 < 0x20 } ?? false) }) {
            return .failure(.specialCharacter(String(bad)))
        }
        let r = root.hasSuffix("/") ? String(root.dropLast()) : root
        return .success("""
        abi <abi/4.0>,
        include <tunables/global>
        profile briglia-chromium-\(uid) "\(r)/\(HeadlessShellPDF.pack)/*-g[0-9]*/\(HeadlessShellPDF.member)" flags=(unconfined) {
          userns,
        }
        profile briglia-chromium-browse-\(uid) "\(r)/\(LinuxBrowsePack.pack)/*-g[0-9]*/\(LinuxBrowsePack.member)" flags=(unconfined) {
          userns,
        }

        """)
    }

    static func profilePath(uid: UInt32) -> String { "/etc/apparmor.d/briglia-chromium-\(uid)" }

    /// Whether setup must (re)install and load the profile (round-1 review,
    /// P2): the file is missing or names another store (a relocated root),
    /// or Briglia has no record that this exact text was loaded (an
    /// install whose `apparmor_parser -r` failed is retried).
    static func profileNeedsInstall(desired: String, existing: String?, loadedSha256: String?) -> Bool {
        existing != desired || loadedSha256 != PackCanonicalJSON.sha256Hex(.string(desired))
    }

    /// `macapps/apparmor-loaded.json`: the text Briglia last loaded.
    static var loadedRecord: URL { MacAppRecords.dir.appendingPathComponent("apparmor-loaded.json") }
    static func loadedSha256() -> String? { (try? PackFS.readJSON([String: String].self, loadedRecord))?["sha256"] }
    static func recordLoaded(_ text: String) { try? PackFS.writeJSON(["sha256": PackCanonicalJSON.sha256Hex(.string(text))], loadedRecord) }

    /// AppArmor's glob for the two patterns above (`*` = any characters but
    /// `/`, `[0-9]` = one digit), used by the selftests to prove which paths
    /// the profile attaches to.
    static func attaches(_ path: String, root: String) -> Bool {
        let r = root.hasSuffix("/") ? String(root.dropLast()) : root
        for (pack, member) in [(HeadlessShellPDF.pack, HeadlessShellPDF.member), (LinuxBrowsePack.pack, LinuxBrowsePack.member)] {
            let prefix = "\(r)/\(pack)/", suffix = "/\(member)"
            guard path.hasPrefix(prefix), path.hasSuffix(suffix), path.count > prefix.count + suffix.count else { continue }
            let gen = path.dropFirst(prefix.count).dropLast(suffix.count)
            guard !gen.contains("/") else { continue }
            // "*-g[0-9]*": some text, then "-g", one digit, then anything (no "/").
            var idx = gen.startIndex
            while let r = gen[idx...].range(of: "-g") {
                if r.upperBound < gen.endIndex, gen[r.upperBound].isASCII, gen[r.upperBound].isNumber { return true }
                idx = gen.index(after: r.lowerBound)
            }
        }
        return false
    }

    /// The store root must keep the default store's protection (§31.7
    /// round-2 note): owned by this user, not writable by group or others,
    /// and the same for every ancestor except root-owned sticky folders.
    static func rootIsProtected(_ root: String, uid: UInt32, privateGroup: ((UInt32, UInt32) -> Bool)? = nil,
                                extendedACL: ((String) -> Bool)? = nil) -> Bool {
        let isPrivate = privateGroup ?? userPrivateGroup
        let hasACL = extendedACL ?? hasExtendedAccessACL
        var path = root
        var first = true
        while true {
            var st = stat()
            guard lstat(path, &st) == 0 else { return false }
            let owner = st.st_uid
            let mode = st.st_mode & 0o7777
            // Group write is no write by other users when the folder's group
            // is this user's private group (Ubuntu's default umask 002 makes
            // ~/.local and its folders 0775; plan v7.11, M6a finding).
            // With an access ACL the group bits are the ACL mask, which can
            // let a named other user write (round-1 review 7): no exception then.
            let groupOK = mode & 0o020 == 0 || (owner == uid && isPrivate(UInt32(st.st_gid), uid) && !hasACL(path))
            if first {
                guard owner == uid, mode & 0o002 == 0, groupOK else { return false }
            } else {
                let sticky = mode & 0o1000 != 0
                guard owner == uid || owner == 0, (mode & 0o002 == 0 && groupOK) || (owner == 0 && sticky) else { return false }
            }
            first = false
            if path == "/" { return true }
            path = (path as NSString).deletingLastPathComponent
            if path.isEmpty { path = "/" }
        }
    }

    /// True when the folder carries a POSIX access ACL (or it cannot be told):
    /// then its group bits are the ACL mask, not the owning group's rights.
    static func hasExtendedAccessACL(_ path: String) -> Bool {
        #if os(Linux)
        // <sys/xattr.h> is not in Swift's Glibc module: lgetxattr by symbol,
        // as OfficeConvert reaches renameat2. Not found → assume an ACL.
        typealias Fn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafeMutableRawPointer?, Int) -> Int
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "lgetxattr") else { return true }
        let n = unsafeBitCast(sym, to: Fn.self)(path, "system.posix_acl_access", nil, 0)
        if n >= 0 { return true }
        return !(errno == ENODATA || errno == ENOTSUP || errno == EOPNOTSUPP)
        #else
        return false
        #endif
    }

    /// A user-private group: the user's own primary group, named like the
    /// user, with no listed member other than the user, and no other
    /// account using it as its primary group.
    static func userPrivateGroup(_ gid: UInt32, _ uid: UInt32) -> Bool {
        guard let pw = getpwuid(uid), pw.pointee.pw_gid == gid, let gr = getgrgid(gid) else { return false }
        let user = String(cString: pw.pointee.pw_name)
        guard String(cString: gr.pointee.gr_name) == user else { return false }
        var m = gr.pointee.gr_mem
        while let p = m?.pointee {
            if String(cString: p) != user { return false }
            m = m?.advanced(by: 1)
        }
        setpwent()
        defer { endpwent() }
        while let e = getpwent() {
            if e.pointee.pw_gid == gid && e.pointee.pw_uid != uid { return false }
        }
        return true
    }

    /// The one-line command (root-owned, 0644, then loaded), for a person.
    static func profileCommand(_ text: String, uid: UInt32) -> String {
        let escaped = text.replacingOccurrences(of: "'", with: "'\\''")
        let dest = profilePath(uid: uid)
        return "t=$(mktemp) && printf '%s' '\(escaped)' > \"$t\" && sudo install -m 0644 -o root -g root \"$t\" \(dest) && sudo apparmor_parser -r \(dest); rm -f \"$t\""
    }

    #if os(Linux)
    static var restrictedUserNamespaces: Bool {
        (try? String(contentsOfFile: "/proc/sys/kernel/apparmor_restrict_unprivileged_userns", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    static var t64: Bool {
        // Debian 13 / Ubuntu 24.04 renamed the libraries (64-bit time_t).
        guard let os = try? String(contentsOfFile: "/etc/os-release", encoding: .utf8) else { return false }
        func value(_ k: String) -> String? {
            os.split(separator: "\n").first { $0.hasPrefix(k + "=") }.map { String($0.dropFirst(k.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        let id = value("ID") ?? "", ver = Double(value("VERSION_ID") ?? "") ?? 0
        return (id == "ubuntu" && ver >= 24.04) || (id == "debian" && ver >= 13) || (value("ID_LIKE") ?? "").contains("ubuntu") && ver >= 24.04
    }

    /// Resolvable sonames, from `ldconfig -p` (the cache; no engine runs).
    static func resolvable() -> Set<String>? {
        for p in ["/sbin/ldconfig", "/usr/sbin/ldconfig"] where RuntimeFS.kind(p) == .regular {
            let tmp = FileManager.default.temporaryDirectory
            let r = GroupProcess.run(p, ["-p"], env: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"], cwd: tmp.path, deadline: 10, outputDir: tmp)
            guard r.end == .exited(0) else { return nil }
            return parseLdconfig(String(decoding: r.stdout, as: UTF8.self))
        }
        return nil
    }

    static func missingSonames(_ needed: [String]) -> [String] {
        if PackSeams.isDev, let forced = PackSeams.env("BRIGLIA_PACK_TEST_MISSING_SONAMES") {
            return forced.split(separator: ",").map(String.init)
        }
        guard let have = resolvable() else { return [] }        // unknown: let the engine report
        return needed.filter { !have.contains($0) }
    }

    static func missingLibrariesFailure(_ missing: [String]) -> HTMLPDFFailure {
        let manager = LinuxPackageMap.detectManager() ?? "apt-get"
        let line = installLine(manager: manager, t64: t64)
        return HTMLPDFFailure(error: "missing_system_libraries", cause: missing.joined(separator: ","),
                              detail: "the PDF engine needs system libraries that are not installed: \(missing.joined(separator: ", "))",
                              userAction: "Install them once with: \(line) (it needs this computer's password), or run Briglia's setup again.",
                              next: [line])
    }

    /// A Chromium need appeared (a render or a Browse fallback): the next
    /// Layer-1 step also installs the libraries and, where needed, the
    /// AppArmor profile (§31.7, D5). Best effort.
    static var needMarker: URL { MacAppRecords.dir.appendingPathComponent("chromium-need.json") }
    static func recordNeed(_ what: String) {
        guard RuntimeFS.kind(needMarker.path) == .absent else { return }
        try? PackFS.writeJSON(["need": what], needMarker)
    }
    static var needed: Bool { RuntimeFS.kind(needMarker.path) == .regular }

    /// What the Layer-1 step must add: library packages (when a soname is
    /// missing) and whether the AppArmor profile is needed and installable.
    static func setupAdditions() -> (packages: [String], profile: String?) {
        guard needed else { return ([], nil) }
        let manager = LinuxPackageMap.detectManager() ?? "apt-get"
        let pkgs = missingSonames(chromiumSonames).isEmpty ? [] : packages(manager: manager, t64: t64)
        var profile: String?
        if restrictedUserNamespaces, let root = PackStore.realPath(PackStorePaths.root.path), rootIsProtected(root, uid: getuid()),
           case .success(let text) = profileText(root: root, uid: getuid()),
           profileNeedsInstall(desired: text, existing: try? String(contentsOfFile: profilePath(uid: getuid()), encoding: .utf8),
                               loadedSha256: loadedSha256()) {
            profile = text
        }
        return (pkgs, profile)
    }

    /// The exact command for the AppArmor profile, or why there is none.
    static func sandboxUserAction() -> String {
        guard restrictedUserNamespaces else {
            return "Chromium's sandbox cannot start on this computer (user namespaces are unavailable). Briglia never prints with the sandbox off."
        }
        let uid = getuid()
        guard let root = PackStore.realPath(PackStorePaths.root.path) else {
            return "Ubuntu's AppArmor setting blocks Chromium's sandbox; run Briglia's setup again to install Briglia's profile."
        }
        guard rootIsProtected(root, uid: uid) else {
            return "Ubuntu's AppArmor setting blocks Chromium's sandbox, and Briglia's tool folder \(root) is writable by other users, so Briglia offers no exemption for it. Move it to a private folder (XDG_DATA_HOME)."
        }
        switch profileText(root: root, uid: uid) {
        case .failure(let p):
            return "Ubuntu's AppArmor setting blocks Chromium's sandbox, and Briglia's tool folder \(root) cannot be named in a profile (\(p)). Set XDG_DATA_HOME to a plain path."
        case .success(let text):
            return "Ubuntu's AppArmor setting blocks Chromium's sandbox. Run Briglia's setup again, or install Briglia's profile once with: \(profileCommand(text, uid: uid))"
        }
    }
    #endif
}

/// The Linux Browse fallback pack (plan §12 M5a, §31.7).
enum LinuxBrowsePack {
    static let pack = "chromium"
    static let member = "chrome/chrome"
}
