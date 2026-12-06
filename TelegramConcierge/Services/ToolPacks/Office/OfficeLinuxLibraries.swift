import Foundation

// MARK: - The system libraries the Linux LibreOffice pack needs (plan §32.4)
//
// Measured on bare Ubuntu, Debian, Fedora and Arch images (x86_64, arm64):
// the sonames `ldd` reports missing for TDF's payload; with exactly these
// packages installed, `.fodt`, DOCX, XLSX and PPTX convert to PDF. Detection
// is a preflight that only reads the dynamic linker's cache (`ldconfig -p`);
// the first-use self-test (§32.5) stays the functional proof. Pure apart from
// `cacheText()`, so every rule is tested on any platform.

enum OfficeLinuxLibraries {
    struct Need: Equatable {
        var sonames: [String]
        var apt: String
        var dnf: String
        var pacman: String
    }

    static let needs: [Need] = [
        Need(sonames: ["libX11.so.6"], apt: "libx11-6", dnf: "libX11", pacman: "libx11"),
        Need(sonames: ["libX11-xcb.so.1"], apt: "libx11-xcb1", dnf: "libX11-xcb", pacman: "libx11"),
        Need(sonames: ["libXext.so.6"], apt: "libxext6", dnf: "libXext", pacman: "libxext"),
        Need(sonames: ["libXinerama.so.1"], apt: "libxinerama1", dnf: "libXinerama", pacman: "libxinerama"),
        Need(sonames: ["libcairo.so.2"], apt: "libcairo2", dnf: "cairo", pacman: "cairo"),
        Need(sonames: ["libcups.so.2"], apt: "libcups2", dnf: "cups-libs", pacman: "libcups"),
        Need(sonames: ["libdbus-1.so.3"], apt: "libdbus-1-3", dnf: "dbus-libs", pacman: "dbus"),
        Need(sonames: ["libfontconfig.so.1"], apt: "libfontconfig1", dnf: "fontconfig", pacman: "fontconfig"),
        Need(sonames: ["libfreetype.so.6"], apt: "libfreetype6", dnf: "freetype", pacman: "freetype2"),
        Need(sonames: ["libglib-2.0.so.0", "libgobject-2.0.so.0", "libgio-2.0.so.0"], apt: "libglib2.0-0", dnf: "glib2", pacman: "glib2"),
        Need(sonames: ["libnss3.so", "libsmime3.so", "libssl3.so"], apt: "libnss3", dnf: "nss", pacman: "nss"),
        Need(sonames: ["libnssutil3.so"], apt: "libnss3", dnf: "nss-util", pacman: "nss"),
        Need(sonames: ["libnspr4.so", "libplc4.so", "libplds4.so"], apt: "libnspr4", dnf: "nspr", pacman: "nspr"),
        Need(sonames: ["libgssapi_krb5.so.2"], apt: "libgssapi-krb5-2", dnf: "krb5-libs", pacman: "krb5"),
    ]

    static var allSonames: [String] { needs.flatMap(\.sonames) }

    /// The `ldconfig -p` ABI tag of a platform (`(libc6,x86-64)`,
    /// `(libc6,AArch64)`).
    static func abiTag(_ p: PackPlatform) -> String? {
        switch p {
        case .linuxX64: return "x86-64"
        case .linuxArm64: return "AArch64"
        case .macosArm64: return nil
        }
    }

    /// Sonames the cache lists for `abi`. A line reads
    /// `\tlibX11.so.6 (libc6,x86-64) => /lib/x86_64-linux-gnu/libX11.so.6`;
    /// a 32-bit entry (`(libc6)`) or another ABI never counts.
    static func present(inCache text: String, abi: String) -> Set<String> {
        var out = Set<String>()
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let open = line.firstIndex(of: "("), let close = line[open...].firstIndex(of: ")"),
                  line.contains("=>") else { continue }
            let name = line[..<open].trimmingCharacters(in: .whitespaces)
            let tags = line[line.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !name.isEmpty, tags.contains(abi) else { continue }
            out.insert(name)
        }
        return out
    }

    /// The needed sonames not in `present`, in table order.
    static func missing(present: Set<String>) -> [String] {
        allSonames.filter { !present.contains($0) }
    }

    /// The distribution packages providing `sonames`, for `manager`, without
    /// duplicates, in table order; nil for an unknown manager.
    static func packages(for sonames: [String], manager: String) -> [String]? {
        var out: [String] = []
        for need in needs where !Set(need.sonames).isDisjoint(with: sonames) {
            let p: String
            switch manager {
            case "apt-get": p = need.apt
            case "dnf": p = need.dnf
            case "pacman": p = need.pacman
            default: return nil
            }
            if !out.contains(p) { out.append(p) }
        }
        return out
    }

    /// `sudo apt-get install -y libxinerama1 …` (only the missing packages).
    static func installLine(missing sonames: [String], manager: String?) -> String? {
        guard let manager, let pkgs = packages(for: sonames, manager: manager), !pkgs.isEmpty else { return nil }
        return (["sudo", manager] + LinuxPackageMap.installArgs(for: manager) + pkgs).joined(separator: " ")
    }

    /// The dynamic linker's cache, or nil when it cannot be read (the
    /// preflight then says nothing and the self-test decides).
    /// Development builds only (selftests): the cache text in place of
    /// `ldconfig -p`.
    nonisolated(unsafe) static var cacheTextOverride: (() -> String?)?

    static func cacheText() -> String? {
        if PackSeams.isDev, let o = cacheTextOverride { return o() }
        #if os(Linux)
        for exe in ["/sbin/ldconfig", "/usr/sbin/ldconfig", "/usr/bin/ldconfig"] where access(exe, X_OK) == 0 {
            let r = RuntimeProcess.runBlocking(exe, ["-p"], env: ["PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"],
                                               cwd: URL(fileURLWithPath: "/"), timeout: 10)
            if r.status == 0, !r.stdout.isEmpty { return r.stdout }
        }
        return nil
        #else
        return nil
        #endif
    }

    /// This machine's missing sonames ([] when the cache cannot be read or
    /// off Linux).
    static func missingHere(platform: PackPlatform? = PackPlatform.current) -> [String] {
        #if !os(Linux)
        if !(PackSeams.isDev && cacheTextOverride != nil) { return [] }
        #endif
        guard let platform, let abi = abiTag(platform), let text = cacheText() else { return [] }
        return missing(present: present(inCache: text, abi: abi))
    }

    /// §32.4: the libraries join the existing Layer-1 sudo step once a
    /// LibreOffice need has appeared, i.e. the pack was requested at least
    /// once: its store folder holds anything (a lock, an install record, a
    /// refusal or a generation, of this pin or an earlier one).
    static func needAppeared() -> Bool {
        !PackFS.names(in: PackStorePaths.packDir(OfficePack.id)).isEmpty
    }

    /// The Layer-1 packages the setup step adds for LibreOffice on this
    /// computer (pure with `missing` and `needAppeared` given).
    static func setupPackages(manager: String, missing: [String], needAppeared: Bool) -> [String] {
        guard needAppeared, !missing.isEmpty else { return [] }
        return packages(for: missing, manager: manager) ?? []
    }
}

/// The LibreOffice pack's identity in the pin table.
enum OfficePack {
    static let id = "libreoffice"
    static let commands = ["soffice", "libreoffice"]
}
