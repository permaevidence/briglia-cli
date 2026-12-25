import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Selftests that re-run the binary from a link or copy in a temporary folder
/// put Briglia's resource bundle beside that image (a symlink), so the child
/// finds it the way an installed binary does. The default build system's
/// `Bundle.module` looks only beside the executable; only
/// `--build-system native` also falls back to the absolute build folder,
/// which hid the missing bundle (M6a gate, built like ci.yml). Test-only.
enum SelftestBundle {
    static let names = ["briglia-cli_briglia.bundle", "briglia-cli_briglia.resources"]

    /// The bundle beside `source`, else the one SwiftPM's accessor resolved.
    static func resolved(beside source: URL) -> URL {
        let dir = source.deletingLastPathComponent()
        if let b = names.map({ dir.appendingPathComponent($0) }).first(where: { RuntimeFS.kind($0.path) == .directory }) { return b }
        return Bundle.module.bundleURL
    }

    /// Links the bundle beside `linked` (no-op when one is already there).
    static func linkBeside(_ linked: URL, source: URL) {
        let bundle = resolved(beside: source)
        let dest = linked.deletingLastPathComponent().appendingPathComponent(bundle.lastPathComponent)
        if RuntimeFS.kind(dest.path) == .absent { try? FileManager.default.createSymbolicLink(at: dest, withDestinationURL: bundle) }
    }
}

/// Darwin can report a different name for a multiply linked executable.
/// Only fixtures that attest a live owner need a separate image. Stage 4
/// dispatches its live sections to individual children even in a full run.
enum SelftestOwnerImage {
    static func required(stage4: String? = nil, phone: [String] = []) -> Bool {
        if ["host-picker-dispatch", "phone-assistant-changes", "assistant-change-interrupted"].contains(where: { phone.contains($0) }) { return true }
        #if canImport(Darwin)
        return stage4 == "directory-observations" || stage4 == "live-rename" ||
            phone.contains {
                ["host-enrollment", "host-enrollment-failures", "manager-enrollment",
                 "host-operation-ledger", "host-discovery"].contains($0)
            }
        #else
        return false
        #endif
    }

    static func failure(_ phase: StaticString) -> ExitCode {
        // Standard output may be a worker's control pipe.
        FileHandle.standardError.write(Data("✖ Selftest owner image failed at \(phase)\n".utf8))
        return ExitCode(1)
    }

    private static let stampKey = "BRIGLIA_SELFTEST_OWNER_IMAGE"

    private static func canonical(_ path: String, phase: StaticString) throws -> String {
        guard let resolved = realpath(path, nil) else { throw failure(phase) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // Both the kernel and Foundation must keep the same spelling. Darwin
    // can shorten /private/tmp back to /tmp. Only create a private leaf
    // under a real, sticky temporary parent, never modify the parent.
    static func phoneParent() throws -> URL {
        #if canImport(Darwin)
        let parents = ["/private/tmp", "/Users/Shared"]
        #else
        let parents = ["/tmp"]
        #endif
        for path in parents {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == 0, info.st_mode & 0o1000 != 0,
                  url.resolvingSymlinksInPath().path.utf8.elementsEqual(path.utf8),
                  try canonical(path, phase: "phone parent").utf8.elementsEqual(path.utf8) else { continue }
            return url
        }
        throw failure("physical phone parent")
    }

    static func phoneRoot() throws -> URL {
        let candidate = try phoneParent().appendingPathComponent(
            PhoneChannelSelftest.rootPrefix + String(UUID().uuidString.prefix(12)), isDirectory: true)
        let root = try makeRoot(candidate)
        do {
            guard root.path.utf8.elementsEqual(candidate.path.utf8),
                  root.resolvingSymlinksInPath().path.utf8.elementsEqual(root.path.utf8)
            else { throw failure("phone root spelling") }
            return root
        } catch {
            rmdir(candidate.path)
            throw error
        }
    }

    static func makeRoot(_ candidate: URL) throws -> URL {
        guard mkdir(candidate.path, 0o700) == 0 else { throw failure("scratch creation") }
        do {
            let root = URL(fileURLWithPath: try canonical(candidate.path, phase: "scratch realpath"), isDirectory: true)
            var info = stat()
            guard lstat(root.path, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o700
            else { throw failure("scratch ownership or mode") }
            return root
        } catch {
            rmdir(candidate.path)
            throw error
        }
    }

    private static func stamp(_ info: stat) -> String {
        let id = HostDir.FileIdentity(info)
        return "\(id.device):\(id.inode)"
    }

    private static func privateCopy(_ info: stat, original: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_uid == geteuid() &&
            HostDir.FileIdentity(info) != HostDir.FileIdentity(original)
    }

    static func copy(_ source: URL, to image: URL, environment: inout [String: String]) throws {
        let realSource = URL(fileURLWithPath: try canonical(source.path, phase: "source realpath"))
        var original = stat(), copied = stat()
        guard lstat(realSource.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG
        else { throw failure("source file") }
        do { try FileManager.default.copyItem(at: realSource, to: image) }
        catch { throw failure("executable copy") }
        // Never change permissions through a link to the build product.
        guard lstat(image.path, &copied) == 0, privateCopy(copied, original: original)
        else { throw failure("independent regular copy") }
        guard chmod(image.path, 0o700) == 0 else { throw failure("copy permissions") }
        guard try canonical(image.path, phase: "copy realpath").utf8.elementsEqual(image.path.utf8)
        else { throw failure("canonical copy path") }
        environment[stampKey] = stamp(copied)
        // The existing group-selection regressions are Darwin-specific.
        // The picker child also requires an independent image on Linux.
        #if canImport(Darwin)
        try regressionChecks(copied, original: original)
        #endif
    }

    // Resolve only the expected path. Normalizing either observation would
    // hide the very alias that the owner checks reject.
    private static func pathFailure(named: String, installed: String, actual: String) -> StaticString? {
        guard installed.utf8.elementsEqual(named.utf8) else { return "installed path" }
        guard actual.utf8.elementsEqual(named.utf8) else { return "kernel path" }
        return nil
    }

    static func verify() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["HOME"] else { throw failure("scratch home") }
        let named = URL(fileURLWithPath: home, isDirectory: true).deletingLastPathComponent()
            .appendingPathComponent(ProcessInfo.processInfo.processName).path
        guard try canonical(named, phase: "child realpath").utf8.elementsEqual(named.utf8)
        else { throw failure("canonical child path") }
        guard let actual = ProcessIdentity.executable(getpid()) else { throw failure("kernel lookup") }
        if let phase = pathFailure(named: named, installed: UpgradeService.executableURL.path, actual: actual) {
            throw failure(phase)
        }
        var info = stat()
        guard lstat(actual, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw failure("running file attributes") }
        guard stamp(info) == env[stampKey] else { throw failure("staged file identity") }
        guard FirstAddAdmission.executableIdentity == HostDir.FileIdentity(info)
        else { throw failure("installed file identity") }
    }

    static func verifySidecar(_ member: MemberLease) throws {
        #if canImport(Darwin)
        guard let side = MemberLeases.readSidecar(member.sidecarURL) else { throw failure("sidecar read") }
        guard side.pid == getpid() else { throw failure("sidecar process") }
        guard side.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8)
        else { throw failure("sidecar path") }
        try verify()
        #endif
    }

    private static func regressionChecks(_ copied: stat, original: stat) throws {
        var linked = copied
        linked.st_nlink = 2
        var alias = copied
        alias.st_mode = mode_t(S_IFLNK)
        guard privateCopy(copied, original: original), !privateCopy(copied, original: copied),
              !privateCopy(linked, original: original), !privateCopy(alias, original: original)
        else { throw failure("copy rejection regression") }
        let path = "/private/tmp/fixture"
        guard pathFailure(named: path, installed: path, actual: path) == nil,
              pathFailure(named: path, installed: "/tmp/fixture", actual: path) != nil,
              pathFailure(named: path, installed: path, actual: "/tmp/fixture") != nil,
              pathFailure(named: "é", installed: "é", actual: "e\u{301}") != nil
        else { throw failure("path comparison regression") }
        guard required(stage4: "directory-observations"), required(stage4: "live-rename"),
              required(phone: ["host-lazy", "host-enrollment"]), required(phone: ["host-enrollment-failures"]),
              required(phone: ["manager-enrollment"]), required(phone: ["host-operation-ledger"]),
              required(phone: ["host-discovery"]), !required(phone: ["host-picker-writer"]),
              !required(stage4: "units"),
              !required(phone: [PhoneChannelSelftest.killGroup, PhoneChannelSelftest.afterKillGroup,
                                "manager-restart", "off"] + PhoneChannelSelftest.execGroups)
        else { throw failure("group selection regression") }
    }
}
