import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Core of the self-update flow, shared by the `briglia upgrade` terminal command
/// and the `/upgrade` chat command: manifest check against the release CDN,
/// checksum-verified download, in-place binary + resource-bundle swap, and —
/// for the chat path — self-restart via execv with a marker file so the
/// restarted process can announce the completed update.
enum UpgradeService {
    /// Signed release channel (docs/RELEASE_SIGNING_PLAN.md §8.1): the update
    /// check trusts ONLY the Ed25519-signed envelope published as a GitHub
    /// Release asset. There is no unsigned metadata path in this binary —
    /// the pre-signature Vercel Blob feed was retired when the transition
    /// window closed (§6.3), and the anti-rollback floor below prevents any
    /// signed release older than the last accepted one.
    static let defaultEnvelopeURL =
        "https://github.com/\(adaCLIReleaseRepository)/releases/latest/download/manifest.sig.json"

    /// Discovery URL only — everything fetched from it is verified against
    /// the pinned key, so an override can at worst deny availability (which
    /// any env-controlling attacker already can). Needed by the staging
    /// pipeline and the publisher tests.
    static var envelopeURL: String {
        ProcessInfo.processInfo.environment["BRIGLIA_ENVELOPE_URL"] ?? defaultEnvelopeURL
    }


    static let platformKey: String? = {
        #if os(macOS) && arch(arm64)
        return "macos-arm64"
        #elseif os(Linux) && arch(x86_64)
        return "linux-x64"
        #elseif os(Linux) && arch(arm64)
        return "linux-arm64"
        #else
        return nil
        #endif
    }()

    struct Update {
        let version: String
        /// The authenticated manifest's release sequence (the barrier's
        /// trust check, MULTI_ASSISTANT_PLAN §5.1).
        var sequence: Int = 0
        let url: String
        let sha256: String
        /// Authenticated exact artifact size from the signed manifest —
        /// the download is bounded by it, never by Content-Length.
        let size: Int64
    }

    enum CheckResult {
        case upToDate(String)
        case available(Update)
        case unsupportedPlatform
        case noBuildForPlatform(version: String, platform: String)
        /// The live manifest is OLDER than the installed version — a release
        /// still publishing (or a publish race). Never "upgrade" onto it.
        case manifestOlder(current: String, manifest: String)
        /// Signed metadata below this install's anti-rollback floor (the
        /// binary's embedded sequence or the persisted highest verified
        /// sequence). Distinct from manifestOlder: this is the signature-era
        /// refusal and may indicate a rollback/freeze attack on the channel.
        case rollbackRefused(liveSequence: Int, floor: Int)
        case failed(String, reason: Failure = .unknown)
    }

    /// Keep the cause independent of the legacy diagnostic. In particular,
    /// an unclassified installer error provides no proof of non-placement.
    enum Failure {
        case refused(UpgradeCoordinator.Reason), offline, cancelled, rolledBack, unknown

        var code: String {
            switch self {
            case .refused(let reason): return reason.rawValue
            case .offline: return "offline"
            case .cancelled: return "cancelled_user"
            case .rolledBack: return "rolled_back"
            case .unknown: return "unknown_outcome"
            }
        }

        static func classify(_ error: Error) -> Self {
            if let failure = error as? UpgradeError { return failure.reason }
            if let failure = error as? BoundedHTTP.FetchError {
                switch failure.cause {
                case .transport: return .offline
                case .size: return .refused(.invalid)
                case .destination: return .refused(.unwritable)
                }
            }
            if let failure = error as? ReleaseVerifyError {
                switch failure {
                case .noPinnedKeys, .unknownKey, .badSignature: return .refused(.trust)
                default: return .refused(.invalid)
                }
            }
            if let error = error as? URLError { return error.code == .cancelled ? .cancelled : .offline }
            if error is CancellationError { return .cancelled }
            if error is PruneArchiveStore.Failure { return .refused(.recovery) }
            if error is CocoaError || error is POSIXError || error is InstallPlacementLock.Failure {
                return .refused(.unwritable)
            }
            return .unknown
        }
    }

    /// Numeric core of a version string: "0.1.4" → [0,1,4], "0.1.0-dev" →
    /// [0,1,0]. Returns nil when the core isn't dotted integers.
    static func versionComponents(_ version: String) -> [Int]? {
        let core = version.split(separator: "-")[0]
        let parts = core.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    /// True when `candidate` is numerically lower than `installed`. Unparseable
    /// versions compare as not-lower — the check must fail open to "offer it"
    /// rather than silently strand an install on a weird version string.
    static func isDowngrade(candidate: String, installed: String) -> Bool {
        guard let c = versionComponents(candidate), let i = versionComponents(installed) else {
            return false
        }
        let count = max(c.count, i.count)
        let cPadded = c + Array(repeating: 0, count: count - c.count)
        let iPadded = i + Array(repeating: 0, count: count - i.count)
        for (a, b) in zip(cPadded, iPadded) where a != b { return a < b }
        return false
    }

    struct UpgradeError: LocalizedError {
        let message: String
        var placementBusy = false
        var reason: Failure = .unknown
        var errorDescription: String? { message }
    }

    /// The installed executable, symlinks resolved — the thing an upgrade
    /// replaces and a restart re-executes.
    static var executableURL: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
    }

    static var installDir: URL { executableURL.deletingLastPathComponent() }

    /// How long a placement waits for the shared install lock
    /// (`InstallPlacementLock`), which other writers hold for seconds.
    static var placementLockWait: TimeInterval {
        (adaCLIVersion.hasSuffix("-dev") ? placementLockWaitForTesting : nil) ?? 60
    }
    /// Selftests (development builds only): a shorter wait.
    nonisolated(unsafe) static var placementLockWaitForTesting: TimeInterval?
    /// Selftests (development builds only): told "staged" (this swap's copies
    /// are in the install folder), "locked" (the placement lock is held) and
    /// "aside" (the installed pair moved aside), with the new binary's path.
    nonisolated(unsafe) static var swapHookForTesting: ((String, URL) -> Void)?
    static func swapHook(_ event: String, _ binary: URL) {
        if adaCLIVersion.hasSuffix("-dev") { swapHookForTesting?(event, binary) }
    }

    static func unreadableTrustMessage(_ why: String) -> String {
        "this computer's release-trust record (\(ReleaseTrustStore.fileURL.path)) cannot be read (\(why)) — no new release is accepted until it can be read"
    }

    static func placementBusyMessage(_ dir: URL) -> String {
        "another install is placing Briglia in \(dir.path) right now — nothing was changed; try again in a minute"
    }

    /// The shared placement lock for `dir` (released by the caller), or nil
    /// where its filesystem has no flock: no writer can lock there, and the
    /// placement goes ahead unlocked, as before. Throws when another writer
    /// holds the lock past `timeout`, or the lock file cannot be opened.
    nonisolated(unsafe) static var noPlacementLockForTesting = false

    static func placementLock(in dir: URL, timeout: TimeInterval = placementLockWait) throws -> InstallPlacementLock? {
        if adaCLIVersion.hasSuffix("-dev"), noPlacementLockForTesting { return nil }
        do {
            guard let lock = try InstallPlacementLock.acquire(in: dir, timeout: timeout) else {
                throw UpgradeError(message: placementBusyMessage(dir), placementBusy: true, reason: .refused(.busy))
            }
            return lock
        } catch let failure as InstallPlacementLock.Failure where failure.lockingUnsupported {
            return nil
        }
    }

    static func installDirWritable() -> Bool {
        FileManager.default.isWritableFile(atPath: installDir.path)
    }

    /// `warn` surfaces non-fatal trust-state problems (corrupt or unwritable
    /// anti-rollback file) without failing the check — per the plan they are
    /// reported, never silently swallowed.
    /// `onManifest` receives the authenticated manifest (display only: the
    /// security wording and the "GitHub may still be updating" line).
    /// Selftests (development builds only): replaces the release check.
    nonisolated(unsafe) static var checkOverrideForTesting: (() async -> CheckResult)?
    nonisolated(unsafe) static var ordinaryFeedForTesting: (() async throws -> ReleaseSigning.Manifest)?
    nonisolated(unsafe) static var ordinaryHostMaximumForTesting: Int?

    static func check(warn: (String) -> Void = { _ in },
                      onManifest: (ReleaseSigning.Manifest) -> Void = { _ in }) async -> CheckResult {
        if adaCLIVersion.hasSuffix("-dev"), let override = checkOverrideForTesting { return await override() }
        guard let platform = platformKey else { return .unsupportedPlatform }
        let policy = ReleasePolicy.effective
        let manifest: ReleaseSigning.Manifest
        do {
            if adaCLIVersion.hasSuffix("-dev"), let feed = ordinaryFeedForTesting {
                manifest = try await feed()
            } else {
                let raw = try await BoundedHTTP.fetchData(
                    url: URL(string: envelopeURL)!, maxBytes: ReleaseSigning.maxEnvelopeBytes)
                manifest = try ReleaseSigning.verifyEnvelope(raw, policy: policy)
            }
        } catch {
            return .failed(error.localizedDescription, reason: .classify(error))
        }
        onManifest(manifest)
        let maximum = (adaCLIVersion.hasSuffix("-dev") ? ordinaryHostMaximumForTesting : nil) ?? HostContext.hostMaximum
        if let refusal = hostFailure(manifest, maximum: maximum) {
            return .failed(refusal.rawValue, reason: .refused(refusal))
        }
        // Anti-rollback floor for THIS trust domain only (channel + pinned
        // artifact location): a staging or mock channel's sequence is never
        // production's floor, and vice versa.
        let trust = ReleaseTrustStore.load(domain: policy.trustDomain)
        // Not known (the file exists but cannot be read): no new release
        // metadata is accepted against it, and nothing is written over it.
        if let why = trust.unreadable {
            return .failed(unreadableTrustMessage(why), reason: .refused(.trust))
        }
        if trust.corrupt {
            warn("⚠ the local release-trust state file is corrupt or in an unrecognized format — rebuilt from this binary's embedded sequence floor (\(adaCLIReleaseSequence))")
        }
        let decision = decide(
            manifest: manifest, installedVersion: adaCLIVersion,
            ownSequence: adaCLIReleaseSequence, persistedSequence: trust.sequence,
            platform: platform)
        // Persist the highest verified sequence only for metadata that passed
        // every check and moved anti-rollback state forward. The store is a
        // locked monotonic merge, so a concurrent check that verified a
        // newer sequence can never be overwritten by this one. A persist
        // failure is reported, never treated as silent success.
        switch decision {
        case .upToDate, .available:
            if manifest.sequence > (trust.sequence ?? 0) {
                do {
                    try ReleaseTrustStore.store(manifest.sequence, domain: policy.trustDomain)
                } catch let unreadable as ReleaseTrustStore.UnreadableError {
                    // The record became unreadable since it was read: not
                    // known, so this release is not accepted either.
                    return .failed(unreadableTrustMessage(unreadable.reason), reason: .refused(.trust))
                } catch {
                    warn("⚠ could not persist the anti-rollback sequence (\(error.localizedDescription)) — the embedded floor still applies")
                }
            }
        default:
            break
        }
        return decision
    }

    /// The update notice's check (security plan v8 §5.1): the same fetch and
    /// verification as `check`, with the 30 s timeout, and NO trust-store
    /// write — the notice path is read-only; only a user-started upgrade
    /// moves the anti-rollback floor.
    static func fetchVerifiedManifest(policy: ReleasePolicy = .effective) async throws -> ReleaseSigning.Manifest {
        let (raw, served) = try await BoundedHTTP.fetchDated(
            url: URL(string: envelopeURL)!, maxBytes: ReleaseSigning.maxEnvelopeBytes, timeout: 30)
        var manifest = try ReleaseSigning.verifyEnvelope(raw, policy: policy)
        manifest.servedAt = served
        return manifest
    }

    /// Pure decision core over an already-AUTHENTICATED manifest — separated
    /// so the selftest can exercise every sequence/version combination.
    static func decide(
        manifest: ReleaseSigning.Manifest, installedVersion: String,
        ownSequence: Int, persistedSequence: Int?, platform: String
    ) -> CheckResult {
        let floor = max(ownSequence, persistedSequence ?? 0)
        if manifest.sequence < floor {
            return .rollbackRefused(liveSequence: manifest.sequence, floor: floor)
        }
        if manifest.sequence == ownSequence {
            if manifest.version == installedVersion {
                return .upToDate(installedVersion)
            }
            if isDowngrade(candidate: manifest.version, installed: installedVersion) {
                return .manifestOlder(current: installedVersion, manifest: manifest.version)
            }
            return .failed("live release repeats this install's sequence \(ownSequence) with a different version (\(manifest.version) vs \(installedVersion)) — refusing inconsistent metadata", reason: .refused(.invalid))
        }
        // manifest.sequence > ownSequence (and >= persisted floor)
        if manifest.version == installedVersion {
            return .failed("live release repeats the installed version \(installedVersion) under a newer sequence \(manifest.sequence) — refusing inconsistent metadata", reason: .refused(.invalid))
        }
        // Release publishing can race; a newer sequence must also carry a
        // strictly newer version. Applies to source builds too: "0.1.4-dev"
        // must not be "upgraded" to 0.1.2.
        if isDowngrade(candidate: manifest.version, installed: installedVersion) {
            return .manifestOlder(current: installedVersion, manifest: manifest.version)
        }
        guard let entry = manifest.platforms[platform] else {
            return .noBuildForPlatform(version: manifest.version, platform: platform)
        }
        var update = Update(
            version: manifest.version, url: entry.url, sha256: entry.sha256, size: entry.size)
        update.sequence = manifest.sequence
        return .available(update)
    }

    /// Download, verify and unpack into a fresh temporary directory, then
    /// validate the unpacked build (bundle-check) — WITHOUT touching the
    /// installation. The barrier path (MULTI_ASSISTANT_PLAN §6.3 step 2)
    /// installs it later under the journal. The caller removes `tempDirectory`.
    /// Selftests (development builds only): a synthetic staged pair.
    nonisolated(unsafe) static var stageOverrideForTesting: ((Update) async throws -> StagedUpgrade)?
    /// Selftests (development builds only): the single-assistant install
    /// swap, synthetic (nothing is downloaded or replaced).
    nonisolated(unsafe) static var installOverrideForTesting: ((Update) async throws -> Void)?
    /// Selftests only (with `installOverrideForTesting`): runs when the swap
    /// begins; then the swap is counted (stage S8, Codex round 2, C2).
    nonisolated(unsafe) static var swapStartedForTesting: (() async -> Void)?
    nonisolated(unsafe) static var swapsForTesting = 0
    nonisolated(unsafe) static var standalonePairForTesting: (StagedUpgrade, URL)?
    /// Selftests (development builds only): runs instead of the exec, then
    /// the process exits 0 (the restart never returns).
    nonisolated(unsafe) static var restartInterceptForTesting: (@MainActor () -> Void)?
    /// Selftests: the argv the intercepted restart would have executed.
    nonisolated(unsafe) static var restartArgumentsForTesting: [String]?

    static func downloadAndStage(_ update: Update, progress: (String) -> Void) async throws -> StagedUpgrade {
        if adaCLIVersion.hasSuffix("-dev"), let override = stageOverrideForTesting { return try await override(update) }
        return try await stageDownload(update, progress: progress)
    }

    nonisolated(unsafe) static var downloadDigestForTesting: (() async throws -> String)?

    private static func stageDownload(_ update: Update, progress: (String) -> Void) async throws -> StagedUpgrade {
        try TurnCheckpointStore.refuseReplacementWithUnfinishedEnvelope()
        progress("Downloading…")
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("briglia-upgrade-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        do {
            let tarball = tmp.appendingPathComponent("briglia.tar.gz")
            guard update.size > 0 else {
                throw UpgradeError(message: "release entry carries no authenticated size — refusing an unbounded download", reason: .refused(.invalid))
            }
            let digest: String
            if adaCLIVersion.hasSuffix("-dev"), let download = downloadDigestForTesting {
                digest = try await download()
            } else {
                digest = try await BoundedHTTP.downloadFile(
                    url: URL(string: update.url)!, to: tarball, expectedBytes: update.size)
            }
            guard digest == update.sha256.lowercased() else {
                throw UpgradeError(message: "checksum mismatch — download corrupted or tampered with; nothing was changed", reason: .refused(.invalid))
            }
            try Task.checkCancellation()
            do { try runOrThrow("/usr/bin/tar", ["-xzf", tarball.path, "-C", tmp.path]) }
            catch let failure as UpgradeError {
                throw UpgradeError(message: failure.message, reason: .refused(.invalid))
            }
            let newBinary = tmp.appendingPathComponent("briglia")
            let newBundle = tmp.appendingPathComponent(BundleCheck.bundleName)
            guard fm.fileExists(atPath: newBinary.path), fm.fileExists(atPath: newBundle.path) else {
                throw UpgradeError(message: "unexpected tarball layout — expected briglia + \(BundleCheck.bundleName)", reason: .refused(.invalid))
            }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newBinary.path)
            do {
                try runOrThrow(newBinary.path, ["bundle-check"], currentDirectory: "/")
            } catch {
                throw UpgradeError(message: "the downloaded build failed verification (\(error.localizedDescription)) — nothing was changed, still on \(adaCLIVersion)", reason: .refused(.invalid))
            }
            return StagedUpgrade(version: update.version, sequence: update.sequence, binary: newBinary, bundle: newBundle, tempDirectory: tmp)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    /// Download, verify, unpack, and swap the installed binary + bundle.
    /// `allowSudo: false` (the chat path) requires a writable install dir —
    /// callers check `installDirWritable()` first for a friendlier message.
    /// `proceed`: the caller's last decision, made after the download and
    /// its verification and right before the swap (a throw: nothing is
    /// changed); once the swap has begun it finishes (stage S8, Codex
    /// round 2, C2: a phone's request whose authority ended meanwhile).
    static func downloadAndInstall(
        _ update: Update,
        allowSudo: Bool,
        publication: () throws -> Void = {},
        proceed: () throws -> Void = {},
        progress: (String) -> Void
    ) async throws {
        try await place(update, allowSudo: allowSudo, publication: publication, proceed: proceed, progress: progress)
        UpgradeBarrier.tookIn(update.sequence)
    }

    private static func place(
        _ update: Update,
        allowSudo: Bool,
        publication: () throws -> Void,
        proceed: () throws -> Void,
        progress: (String) -> Void
    ) async throws {
        func first(_ move: () throws -> Void) throws { try UpgradeBarrier.noting(update.version, update.sequence, firstMove: move) }
        if adaCLIVersion.hasSuffix("-dev"), let (pair, exe) = standalonePairForTesting {
            try installVerified(newBinary: pair.binary, newBundle: pair.bundle, executable: exe,
                                installedBundle: exe.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName),
                                allowSudo: false, proceed: proceed, publication: publication, firstMove: first, progress: progress)
            return
        }
        if adaCLIVersion.hasSuffix("-dev"), let override = installOverrideForTesting {
            // (The override stands for the download and its verification;
            // what follows it, for the swap.)
            try await override(update)
            try proceed()
            try publication()
            if let hook = swapStartedForTesting { await hook() }
            swapsForTesting += 1
            return
        }
        let staged = try await stageDownload(update, progress: progress)
        defer { if let tmp = staged.tempDirectory { try? FileManager.default.removeItem(at: tmp) } }
        try installVerified(newBinary: staged.binary, newBundle: staged.bundle, executable: executableURL,
                            installedBundle: installDir.appendingPathComponent(BundleCheck.bundleName),
                            allowSudo: allowSudo, proceed: proceed, publication: publication, firstMove: first, progress: progress)
    }

    /// The tail of `downloadAndInstall`, after the download and its
    /// verification: the caller's last decision (`proceed`; a throw leaves
    /// the installation as it was), then the swap. One function so the
    /// decision before the swap is exercised by a selftest on a scratch
    /// installation (stage S8, Codex round 3 note); its behaviour is the
    /// previous inline code's. `firstMove` makes the first move, and may
    /// note something before it.
    static func installVerified(newBinary: URL, newBundle: URL, executable: URL, installedBundle: URL,
                                allowSudo: Bool, proceed: () throws -> Void, publication: () throws -> Void = {},
                                firstMove: (() throws -> Void) throws -> Void = { try $0() }, progress: (String) -> Void) throws {
        let dir = executable.deletingLastPathComponent()
        try proceed()
        progress("Installing to \(dir.path)…")
        if FileManager.default.isWritableFile(atPath: dir.path) {
            try atomicSwap(newBinary: newBinary, newBundle: newBundle,
                           executable: executable, installedBundle: installedBundle, proceed: { try proceed(); try publication() }, firstMove: firstMove)
        } else if allowSudo {
            progress("(\(dir.path) is not writable — sudo may ask for your password)")
            try sudoSwap(newBinary: newBinary, newBundle: newBundle,
                         executable: executable, installedBundle: installedBundle, firstMove: firstMove)
        } else {
            throw UpgradeError(message: "\(dir.path) is not writable and sudo is not available here — nothing was changed", reason: .refused(.unwritable))
        }
    }

    /// Deterministic fault injection for the smoke tests — throws at a named
    /// point when BRIGLIA_UPGRADE_FAULT matches it. Inert in normal operation.
    private static func injectedFault(_ point: String) throws {
        if ProcessInfo.processInfo.environment["BRIGLIA_UPGRADE_FAULT"] == point {
            throw UpgradeError(message: "injected test fault: \(point)")
        }
    }

    nonisolated(unsafe) static var standaloneFaultForTesting: ((String) throws -> Void)?
    private static func standaloneFault(_ point: String) throws {
        if adaCLIVersion.hasSuffix("-dev") { try standaloneFaultForTesting?(point) }
    }

    /// Keep pre-move evidence independent of which operations completed.
    /// A missing original or an unverified return always needs repair.
    private struct OriginalPair {
        let executable: URL
        let bundle: URL
        let binaryID: HostDir.FileIdentity?
        let bundleID: HostDir.FileIdentity?
        let contents: UpgradeBarrier.Identity?

        init(_ executable: URL, _ bundle: URL) {
            self.executable = executable
            self.bundle = bundle
            var binaryInfo = stat(), bundleInfo = stat()
            binaryID = lstat(executable.path, &binaryInfo) == 0 && binaryInfo.st_mode & S_IFMT == S_IFREG
                && FileManager.default.isExecutableFile(atPath: executable.path) ? .init(binaryInfo) : nil
            bundleID = lstat(bundle.path, &bundleInfo) == 0 && bundleInfo.st_mode & S_IFMT == S_IFDIR
                && FileManager.default.isReadableFile(atPath: bundle.path) ? .init(bundleInfo) : nil
            contents = binaryID != nil && bundleID != nil
                ? UpgradeBarrier.identity(binary: executable, bundle: bundle) : nil
        }

        func failure(_ error: Error, changed: Bool, recovered: Bool) -> UpgradeError {
            let final = OriginalPair(executable, bundle)
            let message = "install failed mid-swap (\(error.localizedDescription))"
            guard recovered, let binaryID, let bundleID, final.binaryID == binaryID, final.bundleID == bundleID,
                  let contents, contents.bundleHash != "absent", final.contents == contents else {
                return UpgradeError(message: message + " AND restoring the previous version failed — reinstall with the curl installer",
                                    reason: .unknown)
            }
            if !changed {
                return UpgradeError(message: message + " — nothing was changed, still on \(adaCLIVersion)",
                                    reason: .refused(.unwritable))
            }
            return UpgradeError(message: message + " — previous version restored, still on \(adaCLIVersion)",
                                reason: .rolledBack)
        }
    }

    /// Replace the installed binary + bundle with validated files using
    /// same-directory renames (atomic on one volume): move the old files
    /// aside, move the new ones in, and restore the originals if anything
    /// fails. Delete-then-copy was the old approach — a failure mid-way left
    /// no working install at all.
    private static func atomicSwap(
        newBinary: URL, newBundle: URL, executable: URL, installedBundle: URL, proceed: () throws -> Void,
        firstMove: (() throws -> Void) throws -> Void
    ) throws {
        let fm = FileManager.default
        let dir = executable.deletingLastPathComponent()
        // Stage inside the install dir so every move below is a same-volume
        // rename, not a cross-device copy. Every name is this invocation's
        // own: another upgrade at the same time never touches these files,
        // and this one touches no one else's.
        let token = UUID().uuidString.prefix(8).lowercased()
        let stagedBinary = dir.appendingPathComponent(".briglia-upgrade-staged-bin-\(token)")
        let stagedBundle = dir.appendingPathComponent(".briglia-upgrade-staged-bundle-\(token)")
        let oldBinary = dir.appendingPathComponent(".briglia-upgrade-old-bin-\(token)")
        let oldBundle = dir.appendingPathComponent(".briglia-upgrade-old-bundle-\(token)")
        defer {
            try? fm.removeItem(at: stagedBinary)
            try? fm.removeItem(at: stagedBundle)
        }
        try fm.copyItem(at: newBinary, to: stagedBinary)
        try fm.copyItem(at: newBundle, to: stagedBundle)
        swapHook("staged", newBinary)
        // The shared placement lock (the Mac app's install and the installer
        // script take it too), held around the renames below only.
        let placement = try placementLock(in: dir)
        defer { placement?.release() }
        swapHook("locked", newBinary)
        let original = OriginalPair(executable, installedBundle)
        // The caller's last decision again, now that the lock is held: the
        // wait for it can outlast the authority that asked (a phone's request).
        try proceed()

        var movedBinaryAside = false
        var movedBundleAside = false
        var newBinaryPlaced = false
        var newBundlePlaced = false
        do {
            try firstMove {
                try standaloneFault("binary-aside")
                try fm.moveItem(at: executable, to: oldBinary)
            }
            movedBinaryAside = true
            if fm.fileExists(atPath: installedBundle.path) {
                try fm.moveItem(at: installedBundle, to: oldBundle)
                movedBundleAside = true
            }
            swapHook("aside", newBinary)
            try fm.moveItem(at: stagedBinary, to: executable)
            newBinaryPlaced = true
            try injectedFault("bundle-move")
            try standaloneFault("bundle-in")
            try fm.moveItem(at: stagedBundle, to: installedBundle)
            newBundlePlaced = true
            try standaloneFault("verify")
            try runOrThrow(executable.path, ["bundle-check"], currentDirectory: "/")
        } catch {
            // Recover each component independently. Never return an aside
            // over a replacement whose removal failed.
            let binaryRemoved = !newBinaryPlaced || ((try? standaloneFault("remove-binary")) != nil
                && (try? fm.removeItem(at: executable)) != nil)
            let bundleRemoved = !newBundlePlaced || ((try? standaloneFault("remove-bundle")) != nil
                && (try? fm.removeItem(at: installedBundle)) != nil)
            let binaryReturned = !movedBinaryAside || (binaryRemoved && (try? standaloneFault("return-binary")) != nil
                && (try? fm.moveItem(at: oldBinary, to: executable)) != nil)
            let bundleReturned = !movedBundleAside || (bundleRemoved && (try? standaloneFault("return-bundle")) != nil
                && (try? fm.moveItem(at: oldBundle, to: installedBundle)) != nil)
            throw original.failure(error, changed: movedBinaryAside || movedBundleAside,
                recovered: binaryRemoved && bundleRemoved && binaryReturned && bundleReturned)
        }
        try? fm.removeItem(at: oldBinary)
        try? fm.removeItem(at: oldBundle)
    }

    /// The sudo mirror of atomicSwap for root-owned install dirs (interactive
    /// only): same stage → backup → place → verify → rollback contract, each
    /// step a sudo subprocess. The non-atomic copies (`install`, `cp -R`)
    /// target STAGING paths inside the install dir first — a partial copy
    /// leaves the installation untouched — and every mutation of the live
    /// paths is a same-volume `mv` (atomic rename). The old `cp -R` straight
    /// onto the live bundle path could die half-copied with its tracking flag
    /// still false, and the rollback's `mv` would then nest the backup INSIDE
    /// the partial directory instead of replacing it. A mid-sequence sudo
    /// credential expiry re-prompts — acceptable, since a human is present on
    /// this path by definition.
    private static func sudoSwap(
        newBinary: URL, newBundle: URL, executable: URL, installedBundle: URL, firstMove: (() throws -> Void) throws -> Void
    ) throws {
        // interactive: sudo may prompt at any step (initial password, or a
        // mid-sequence credential expiry) and must own the terminal to do it.
        func sudo(_ args: [String]) throws {
            try runOrThrow("/usr/bin/sudo", args, interactive: true)
        }
        let fm = FileManager.default
        let dir = executable.deletingLastPathComponent()
        let stagedBinary = dir.appendingPathComponent(".briglia-upgrade-staged-bin")
        let stagedBundle = dir.appendingPathComponent(".briglia-upgrade-staged-bundle")
        let oldBinary = dir.appendingPathComponent(".briglia-upgrade-old-bin")
        let oldBundle = dir.appendingPathComponent(".briglia-upgrade-old-bundle")
        try sudo(["rm", "-rf", stagedBinary.path, stagedBundle.path,
                                         oldBinary.path, oldBundle.path])

        // Stage first: failures here leave the installation fully intact.
        do {
            try sudo(["install", "-m", "755", newBinary.path, stagedBinary.path])
            try sudo(["cp", "-R", newBundle.path, stagedBundle.path])
        } catch {
            try? sudo(["rm", "-rf", stagedBinary.path, stagedBundle.path])
            throw UpgradeError(message: "staging the new files failed (\(error.localizedDescription)) — nothing was changed, still on \(adaCLIVersion)")
        }

        let original = OriginalPair(executable, installedBundle)
        var movedBinaryAside = false
        var movedBundleAside = false
        var newBinaryPlaced = false
        var newBundlePlaced = false
        do {
            try firstMove { try sudo(["mv", executable.path, oldBinary.path]) }
            movedBinaryAside = true
            if fm.fileExists(atPath: installedBundle.path) {
                try sudo(["mv", installedBundle.path, oldBundle.path])
                movedBundleAside = true
            }
            try sudo(["mv", stagedBinary.path, executable.path])
            newBinaryPlaced = true
            try sudo(["mv", stagedBundle.path, installedBundle.path])
            newBundlePlaced = true
            try runOrThrow(executable.path, ["bundle-check"], currentDirectory: "/")
        } catch {
            let binaryRemoved = !newBinaryPlaced || (try? sudo(["rm", "-f", executable.path])) != nil
            let bundleRemoved = !newBundlePlaced || (try? sudo(["rm", "-rf", installedBundle.path])) != nil
            let binaryReturned = !movedBinaryAside || (binaryRemoved && !fm.fileExists(atPath: executable.path)
                && (try? sudo(["mv", oldBinary.path, executable.path])) != nil)
            let bundleReturned = !movedBundleAside || (bundleRemoved && !fm.fileExists(atPath: installedBundle.path)
                && (try? sudo(["mv", oldBundle.path, installedBundle.path])) != nil)
            try? sudo(["rm", "-rf", stagedBinary.path, stagedBundle.path])
            throw original.failure(error, changed: movedBinaryAside || movedBundleAside,
                recovered: binaryRemoved && bundleRemoved && binaryReturned && bundleReturned)
        }
        try? sudo(["rm", "-rf", oldBinary.path, oldBundle.path,
                                          stagedBinary.path, stagedBundle.path])
    }

    // MARK: - Self-restart (chat-path upgrades)

    private static var restartMarkerURL: URL {
        StoragePaths.dataRoot.appendingPathComponent("upgrade_restart.json")
    }

    /// Why the in-place exec happened — decides the "back online" wording.
    enum RestartKind: String, Codable {
        case upgrade    // /upgrade: a new version was just installed
        case restart    // /restart: same version, reload config at startup
    }

    private struct RestartMarker: Codable {
        let version: String
        let at: Date
        // Absent in markers written by pre-/restart versions → upgrade.
        let kind: RestartKind?
        // Multi-assistant upgrade barrier (absent otherwise): the barrier
        // and the lease uuid this process held before the exec.
        var barrierId: String?
        var oldLease: String?
        // (Experimental phone channel.) The channel the command was given
        // on, written only when a phone link exists: absent otherwise, and
        // the marker's bytes are then what they always were.
        var channel: ChannelAddress?
        var intentID: String?
    }

    struct RestartInfo {
        let version: String; let kind: RestartKind; let barrierId: String?; let oldLease: String?
        var channel: ChannelAddress? = nil
        var intentID: String?
    }

    static func writeRestartMarker(version: String, kind: RestartKind = .upgrade,
                                   barrierId: String? = nil, oldLease: String? = nil, channel: ChannelAddress? = nil, intentID: String? = nil) {
        let marker = RestartMarker(version: version, at: Date(), kind: kind, barrierId: barrierId, oldLease: oldLease, channel: channel, intentID: intentID)
        if let data = try? JSONEncoder().encode(marker) {
            try? PrivateStorage.writeAtomically(data, to: restartMarkerURL)
        }
    }

    /// A restart that will not happen (a stop was accepted while it was on
    /// its way): its announcement goes with it.
    static func clearRestartMarker() {
        try? FileManager.default.removeItem(at: restartMarkerURL)
    }

    /// Returns the marker when this process is a post-exec restart, deleting
    /// it. Stale markers (an exec that never happened, a manual restart days
    /// later) are discarded silently.
    static func consumeRestartMarker() -> RestartInfo? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: restartMarkerURL) else { return nil }
        try? fm.removeItem(at: restartMarkerURL)
        guard let marker = try? JSONDecoder().decode(RestartMarker.self, from: data),
              Date().timeIntervalSince(marker.at) < 15 * 60 else { return nil }
        return RestartInfo(version: marker.version, kind: marker.kind ?? .upgrade,
                           barrierId: marker.barrierId, oldLease: marker.oldLease, channel: marker.channel, intentID: marker.intentID)
    }

    /// Only the non-hosted repair observer supplies a different, verified
    /// executable. Concurrent restart requests keep their own launch path.
    @TaskLocal static var sharedRepairExecutable: URL?

    /// Replace this process with the (just-swapped) installed binary, keeping
    /// PID, terminal, and stdio. Children are shut down first so nothing the
    /// old image spawned outlives its registries; the instance lock's fd is
    /// FD_CLOEXEC, so the lock releases exactly at exec and the new image
    /// reacquires it during normal startup.
    @MainActor
    static func restartNow() -> Never {
        // RestartArgv: the process's own argv, except for a chat promoted
        // from the menu / quick setup, which restarts as `briglia chat`.
        let restartArguments = RestartArgv.current
        // Host contract: an accepted quit is never followed by an in-place
        // restart. The commands refuse, and a restart already on its way
        // gives way at its last suspension (`HostQuit.parkIfClosing`); the
        // accepted request ends the process. Nothing reaches this line
        // after an accepted quit (no suspension lies between that hook and
        // this call). If something ever does, it gives way here too, starts
        // nothing, and after a bound ends with the accepted quit's record.
        if HostQuit.refusesReexec {
            // (Until the accepted quit's own bound: by then it has ended
            // the process. No wait of its own is added.)
            let limit = HostExitPlan.deadline ?? ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
            // This fallback reached the deadline without a graceful join.
            // Keep the instance lease until process teardown, as for force.
            HostExitPlan.writeFinalRecord()
            exit(0)
        }
        if adaCLIVersion.hasSuffix("-dev"), let intercept = restartInterceptForTesting {
            restartArgumentsForTesting = restartArguments
            intercept()
            fflush(stdout)
            exit(0)
        }
        TerminalSession.shutdownChildProcesses()
        // Wait for a private-runtime commit in progress (security plan v24
        // §7.8.1 step 10): taking the selection lock means no commit holds
        // it; O_CLOEXEC releases it at the exec.
        let runtimeLock = try? RuntimeLock.acquire(RuntimePaths.selectionLock, timeout: 60)
        _ = runtimeLock
        fflush(stdout)
        fflush(stderr)
        var argv: [UnsafeMutablePointer<CChar>?] = restartArguments.map { strdup($0) }
        argv.append(nil)
        // Host contract: the new image is the same instance, one image on;
        // a hosted daemon records the restart, and the new image removes
        // the record as its first act (found with the process gone, it
        // says the restart was interrupted).
        HostContext.prepareForReexec()
        HostExitRecord.write(.reexec)
        // No connection may be taken between here and the exec without its
        // close-on-exec flag (the accepting thread holds this lock around
        // `accept` and the flag).
        ExecDescriptors.holdForExec()
        execv(HostReexecSeam.path((sharedRepairExecutable ?? executableURL).path), argv)
        // Only reached when exec itself failed — the swapped binary exists
        // (bundle-check passed), so this is exotic. Exit loudly; the marker
        // stays for the user's manual relaunch to announce.
        perror("execv")
        exit(1)
    }

    /// `interactive: true` lends the child the terminal's foreground slot
    /// (TerminalHandoff) so it can prompt — required for every sudo call:
    /// Foundation spawns children into a background process group, and a
    /// background sudo reading the tty for a password is SIGTTIN-stopped
    /// forever. Only the standalone `briglia upgrade` command reaches the sudo
    /// path, so no REPL thread is reading stdin concurrently. Non-prompting
    /// children (tar, bundle-check) stay on the plain spawn: the in-chat
    /// upgrade path runs those while the REPL reader owns stdin.
    private static func runOrThrow(
        _ launchPath: String, _ arguments: [String], currentDirectory: String? = nil,
        interactive: Bool = false
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
        }
        if interactive {
            try TerminalHandoff.runLendingForeground(process)
        } else {
            try process.run()
            process.waitUntilExit()
        }
        guard process.terminationStatus == 0 else {
            throw UpgradeError(message: "`\(launchPath) \(arguments.joined(separator: " "))` failed (exit \(process.terminationStatus))")
        }
    }
}
