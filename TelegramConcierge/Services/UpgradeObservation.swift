import Foundation

/// A verified observation, independent of delivery state. It never advances
/// the trust floor or the notice schedule. Bind caches to this trust domain,
/// installed baseline and platform, and re-read the floor before offering.
struct UpgradeObservation: Codable, Equatable {
    let checkedAt: Int
    var check: String
    var domain = UpdateNoticeService.noticeDomain(.effective)
    var platform = UpgradeService.platformKey
    var baseline = adaCLIReleaseSequence
    var latest: UpgradeSelection.Target?
    var security = "unknown"
    var eligible = false
    var expires: Int?
    var failure: String?

    var newer: Bool { (latest?.sequence ?? 0) > baseline }
    var noBuild: Bool { check == "ok" && newer && !eligible }
    var selection: UpgradeSelection {
        UpgradeSelection(cli: check == "ok" && newer && eligible ? latest : nil)
    }

    func fresh(now: Int) -> Bool {
        check == "ok" && checkedAt <= now && checkedAt >= now - 3600 && (expires ?? 0) > now
    }

    static func verified(_ manifest: ReleaseSigning.Manifest, now: Int, floor: Int?,
                         platform: String? = UpgradeService.platformKey) -> Self {
        var result = Self(checkedAt: now, check: "failed", failure: "manifest_invalid")
        guard let platform else { result.failure = "no_build"; return result }
        result.platform = platform
        switch UpgradeService.decide(manifest: manifest, installedVersion: adaCLIVersion,
                                     ownSequence: adaCLIReleaseSequence, persistedSequence: floor, platform: platform) {
        case .available, .upToDate, .noBuildForPlatform: break
        case .rollbackRefused, .manifestOlder: result.failure = "older_feed"; return result
        default: return result
        }
        let artifact = manifest.platforms[platform]
        let security = ReleaseSecurity.parse(payload: manifest.payload, sequence: manifest.sequence).security
        switch ReleaseSecurity.classify(security, installed: adaCLIReleaseSequence) {
        case .critical: result.security = "critical"
        case .recommended: result.security = "fixes"
        case .none: result.security = "none"
        case .noneKnown, .unknown: result.security = "unknown"
        }
        result.check = "ok"
        result.failure = nil
        result.latest = .init(version: manifest.version, sequence: manifest.sequence,
                              contentDigest: ReleaseSecurity.contentId(payload: manifest.payload) ?? ReleaseSecurity.digest(manifest.payload),
                              artifactDigest: artifact?.sha256 ?? "")
        result.expires = Int(manifest.expires.timeIntervalSince1970)
        result.eligible = artifact != nil
        return result
    }

    static func current(_ view: UpgradeIntentStore.Snapshot?, now: Int) -> Self {
        let (setting, notice) = UpdateNoticeStore.snapshot()
        var choices = [view?.observation, setting.enabled ? notice?.upgradeObservation : nil].compactMap { $0 }
        if setting.enabled, notice?.lastCheckProblem != nil, let attempt = notice?.lastAttempt {
            choices.append(Self(checkedAt: Int(attempt.timeIntervalSince1970), check: "failed"))
        }
        let domain = UpdateNoticeService.noticeDomain(.effective)
        guard let observed = choices.filter({ $0.domain == domain && $0.platform == UpgradeService.platformKey
            && $0.baseline == adaCLIReleaseSequence }).max(by: { $0.checkedAt < $1.checkedAt }) else {
            return Self(checkedAt: 0, check: setting.enabled ? "none" : "off")
        }
        guard observed.check == "ok" else { return Self(checkedAt: observed.checkedAt, check: "failed") }
        let trust = ReleaseTrustStore.load(domain: ReleasePolicy.effective.trustDomain)
        guard trust.unreadable == nil, let latest = observed.latest,
              ["critical", "fixes", "none", "unknown"].contains(observed.security),
              !observed.eligible || latest.valid,
              latest.sequence >= max(adaCLIReleaseSequence, trust.sequence ?? 0),
              (observed.expires ?? 0) > now else {
            return Self(checkedAt: observed.checkedAt, check: "failed")
        }
        return observed
    }

    var message: String {
        guard check == "ok", let latest else { return "Couldn’t check for updates (\(failure ?? "failed"))." }
        if noBuild { return "Briglia \(latest.version) has no compatible build for this computer." }
        return newer ? "Briglia \(latest.version) is available." : "Briglia is up to date (\(latest.version))."
    }
}

extension ConversationManager {
    nonisolated(unsafe) static var upgradeFetchForTesting: (() async throws -> ReleaseSigning.Manifest)?

    /// Explicit and pending checks share verification, not the automatic
    /// check's settings, scheduling or notice consumption.
    func checkUpgradeNow(generation: Int?, pendingID: String? = nil) async throws -> UpgradeObservation {
        guard !isRestoringMind else { throw UpgradeRefusal.busy }
        if let pendingID {
            let at = upgradeClock()
            let mayCheck = try UpgradeIntentStore.live.transaction(now: at) { files, view -> Bool in
                guard view.epoch.generation == generation, var active = view.active,
                      active.id == pendingID, active.pending else { throw UpgradeRefusal.stale }
                switch active.validity(for: .cli, read: { $0.validity() }) {
                case .valid: return true
                case .unknown: return false
                case .revoked:
                    active.finish(.revoked, code: "revoked", now: at)
                    try files.save(active)
                    return false
                }
            }
            guard mayCheck else { throw UpgradeRefusal.revoked }
        }
        let manifest: ReleaseSigning.Manifest?
        let failure: String
        do {
            if adaCLIVersion.hasSuffix("-dev"), let fetch = Self.upgradeFetchForTesting {
                manifest = try await fetch()
            } else {
                manifest = try await UpgradeService.fetchVerifiedManifest()
            }
            failure = ""
        } catch {
            manifest = nil
            failure = error is ReleaseVerifyError ? "manifest_invalid" : "offline"
        }
        let now = upgradeClock()
        guard !isRestoringMind, !Task.isCancelled else { throw UpgradeRefusal.busy }
        let trust = ReleaseTrustStore.load(domain: ReleasePolicy.effective.trustDomain)
        let result: UpgradeObservation
        if let manifest, trust.unreadable == nil {
            result = .verified(manifest, now: now, floor: trust.sequence)
        } else {
            result = UpgradeObservation(checkedAt: now, check: "failed", failure: trust.unreadable == nil ? failure : "trust_refused")
        }
        guard let generation else { return result }
        try UpgradeIntentStore.live.transaction(now: now) { files, view in
            guard generation == view.epoch.generation else { throw UpgradeRefusal.stale }
            try files.write(result, "check.json")
            guard var record = view.active, record.pending, pendingID == record.id else { return }
            switch record.validity(for: .cli, read: { $0.validity() }) {
            case .valid: record.checked(result, now: now)
            case .unknown: return
            case .revoked: record.finish(.revoked, code: "revoked", now: now)
            }
            try files.save(record)
        }
        return result
    }

    /// The one C1b executor seam. Re-enter on startup, admission and after
    /// a check or replacement. C1a deliberately parks every waiting step.
    func resumeUpgradeIntent(after minimumDelay: Int = 0) {
        guard AssistantProfile.isDefault, !isRestoringMind, pendingUpgradeCheck == nil,
              let record = UpgradeIntentStore.live.read(now: upgradeClock()).value?.active else { return }
        guard record.pending else { return } // C1b starts the waiting executor here.
        pendingUpgradeCheck = Task { @MainActor [weak self] in
            let delay = max(minimumDelay, min(14400, (record.retryAt ?? 0) - (self?.upgradeClock() ?? 0)))
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
            guard let self, !Task.isCancelled else { return }
            var resumeAfter: Int?
            defer {
                if !Task.isCancelled {
                    self.pendingUpgradeCheck = nil
                    if let resumeAfter { self.resumeUpgradeIntent(after: resumeAfter) }
                }
            }
            guard !self.isRestoringMind, let current = UpgradeIntentStore.live.read(now: self.upgradeClock()).value?.active,
                  current.id == record.id, current.pending else { return }
            do {
                _ = try await self.checkUpgradeNow(generation: record.generation, pendingID: record.id)
                self.sendPhoneStateChanged()
            } catch {
                // A temporarily unreadable authority or busy replacement
                // grants nothing. Revisit without consuming a network retry.
                resumeAfter = 60
                return
            }
            guard let after = UpgradeIntentStore.live.read(now: self.upgradeClock()).value?.active else { return }
            resumeAfter = after.pending && after.retryAt == current.retryAt ? 60 : 0
        }
    }
}
