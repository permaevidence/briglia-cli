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
    // Keep platform availability separate from this image's host gate.
    var eligible = false
    var minimumHostAPI: Int?
    var needsHost: Bool { needsApp(above: HostContext.hostMaximum) }
    func needsApp(above maximum: Int) -> Bool { (minimumHostAPI ?? 1) > maximum }
    var installable: Bool { eligible && !needsHost }
    var expires: Int?
    var failure: String?
    /// A later check got no answer. What this one found is still offered, for `keptFor` after it.
    var failedAt: Int?
    static let keptFor = 86400
    /// The signed release time, the hours to wait after it, and when this computer first saw the version: the later
    /// one of its own clock and the server's. Nil: the server didn't say its time, so that look proves nothing.
    var published: Int?
    var waitHours: Int?
    var firstSeen: Int?
    /// By how much this computer's clock was ahead of the server's when it looked. Nil as above.
    var clockAhead: Int?

    /// From when on this version may be installed without anybody asking for it. Nil: not at all for now.
    /// The release time is signed before the owner approves the release, so it can be hours early. A version this
    /// computer has seen for the shortest wait was public for at least that long. Nobody saw it before it was signed:
    /// then the clock was slow. Also named when it needs a newer Mac app first, because an update of both includes it.
    /// Both clocks have to say that it is over, this computer's and the server's: one that was wrong alone, then or
    /// now, only makes it longer. By this computer's clock:
    var automaticAt: Int? { automaticFrom.flatMap { from in clockAhead.map { from + $0 } } }
    /// By the server's, for the Mac app: that knows both times itself.
    var automaticFrom: Int? {
        let times = 0...(1 << 40)
        guard selection.cli != nil, failedAt == nil, let published, let waitHours, let firstSeen, let clockAhead,
              times.contains(published), times.contains(firstSeen), times.contains(clockAhead),
              UpgradeService.waits.contains(waitHours) else { return nil }
        return max(published + waitHours * 3600, max(published, firstSeen) + UpgradeService.shortestWait * 3600)
    }

    /// Seeing the same version again doesn't start its wait again. A check from the future doesn't count: the clock
    /// was set back since.
    func seen(since earlier: [Self]) -> Self {
        guard check == "ok", let latest else { return self }
        var result = self
        result.firstSeen = earlier.filter { $0.check == "ok" && $0.latest == latest && $0.domain == domain && $0.baseline == baseline
            && $0.checkedAt <= checkedAt }
            .compactMap(\.firstSeen).min().map { min($0, firstSeen ?? $0) } ?? firstSeen
        return result
    }

    var newer: Bool { (latest?.sequence ?? 0) > baseline }
    var noBuild: Bool { check == "ok" && newer && !eligible }
    var selection: UpgradeSelection {
        UpgradeSelection(cli: check == "ok" && newer && eligible ? latest : nil)
    }

    func fresh(now: Int) -> Bool {
        // After a failed check the request looks again, with its own retries.
        check == "ok" && failedAt == nil && checkedAt <= now && checkedAt >= now - 3600 && (expires ?? 0) > now
    }

    static func verified(_ manifest: ReleaseSigning.Manifest, now: Int, floor: Int?,
                         platform: String? = UpgradeService.platformKey) -> Self {
        var result = Self(checkedAt: now, check: "failed", failure: "manifest_invalid")
        guard let platform else { result.failure = "no_build"; return result }
        guard let minimum = UpgradeService.minimumHostAPI(manifest) else { return result }
        result.minimumHostAPI = minimum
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
                              artifactDigest: artifact.map {
                                  ReleaseSecurity.digest(Data("\($0.size)|\($0.sha256)|\($0.url)".utf8))
                              } ?? "")
        result.expires = Int(manifest.expires.timeIntervalSince1970)
        result.eligible = artifact != nil
        result.published = Int(manifest.published.timeIntervalSince1970)
        result.waitHours = UpgradeService.automaticWait(manifest)
        if let served = manifest.servedAt.map({ Int($0.timeIntervalSince1970) }) {
            result.firstSeen = max(served, now)
            result.clockAhead = max(0, now - served)
        }
        return result
    }

    /// The last word of several checks; of two in the same second, the first
    /// named. One that got no answer doesn't take back the release an earlier
    /// one found. One from the future is from before the clock was set back.
    static func last(of choices: [Self], now: Int) -> Self? {
        let domain = UpdateNoticeService.noticeDomain(.effective)
        let mine = choices.filter { $0.domain == domain && $0.platform == UpgradeService.platformKey
            && $0.baseline == adaCLIReleaseSequence && $0.checkedAt <= now + 300 }
        let failures = mine.compactMap { choice -> Self? in
            guard choice.check == "ok" else { return choice }
            return choice.failedAt.map { Self(checkedAt: $0, check: "failed", failure: "offline") }
        }
        let good = mine.filter { $0.check == "ok" }.max { $0.checkedAt < $1.checkedAt }?.seen(since: mine)
        guard let failed = failures.max(by: { $0.checkedAt < $1.checkedAt }) else { return good }
        guard var good else { return failed }
        good.failedAt = nil
        if good.checkedAt >= failed.checkedAt { return good }
        // An answer that was refused counts until a good one comes, also when later checks get none.
        guard !failures.contains(where: { $0.failure != "offline" && $0.checkedAt > good.checkedAt }),
              good.newer, good.checkedAt >= now - keptFor else { return failed }
        good.failedAt = failed.checkedAt
        return good
    }

    static func current(_ view: UpgradeIntentStore.Snapshot?, now: Int) -> Self {
        let (setting, notice) = UpdateNoticeStore.snapshot()
        var choices = [view?.observation, setting.enabled ? notice?.upgradeObservation : nil].compactMap { $0 }
        if setting.enabled, notice?.lastCheckProblem != nil, let attempt = notice?.lastAttempt {
            choices.append(Self(checkedAt: Int(attempt.timeIntervalSince1970), check: "failed",
                                failure: notice?.lastCheckOffline == true ? "offline" : nil))
        }
        guard let observed = last(of: choices, now: now) else {
            return Self(checkedAt: 0, check: setting.enabled ? "none" : "off")
        }
        guard observed.check == "ok" else { return Self(checkedAt: observed.checkedAt, check: "failed") }
        let trust = ReleaseTrustStore.floor(at: ReleaseTrustStore.fileURL, for: ReleasePolicy.effective.trustDomain)
        guard trust.unreadableReason == nil, let latest = observed.latest,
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
        if newer && needsHost { return "Briglia \(latest.version) needs a newer Mac app." }
        return newer ? "Briglia \(latest.version) is available." : "Briglia is up to date (\(latest.version))."
    }
}

extension ConversationManager {
    nonisolated(unsafe) static var upgradeFetchForTesting: (() async throws -> ReleaseSigning.Manifest)?

    /// Explicit and pending checks share verification, not the automatic
    /// check's settings, scheduling or notice consumption.
    private func fetchUpgradeObservation() async throws -> UpgradeObservation {
        guard !upgradeWorkerClosing, !isRestoringMind, !Task.isCancelled else { throw UpgradeRefusal.busy }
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
        guard !upgradeWorkerClosing, !isRestoringMind, !Task.isCancelled else { throw UpgradeRefusal.busy }
        let trust = ReleaseTrustStore.floor(at: ReleaseTrustStore.fileURL, for: ReleasePolicy.effective.trustDomain)
        let result: UpgradeObservation
        if let manifest, trust.unreadableReason == nil {
            result = .verified(manifest, now: now, floor: trust.sequence)
        } else {
            result = UpgradeObservation(checkedAt: now, check: "failed", failure: trust.unreadableReason == nil ? failure : "trust_refused")
        }
        return result
    }

    func checkUpgradeNow() async throws -> String {
        guard !upgradeWorkerClosing else { throw UpgradeRefusal.busy }
        let check = upgradeShutdown.begin()
        defer {
            upgradeShutdown.checks[check] = nil
            upgradeShutdown.finish(check)
        }
        let store = UpgradeIntentStore.live
        // Establish the generation before fetching. Never publish across a
        // wipe, even if contention clears during a one-off check.
        var generation: Int?
        for delay in [0, 50, 150, 300, 500] {
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) }
            guard !upgradeWorkerClosing, !isRestoringMind, !Task.isCancelled else { throw UpgradeRefusal.busy }
            let now = upgradeClock()
            switch store.read(now: now) {
            case .busy: continue
            case .absent:
                do { generation = try store.startup(now: now).epoch.generation }
                catch UpgradeRefusal.busy { continue }
            case .value(let view): generation = view.epoch.generation
            case .notKnown: break
            }
            break
        }
        guard !upgradeWorkerClosing else { throw UpgradeRefusal.busy }
        // One that quickly got no answer is tried once more. The Mac app waits 20 seconds for the result.
        let fetch = Task { () -> UpgradeObservation in
            let began = ContinuousClock.now
            let first = try await self.fetchUpgradeObservation()
            guard first.check == "failed", first.failure == "offline", ContinuousClock.now - began < .seconds(5) else { return first }
            await self.waitForUpgrade(3)
            return try await self.fetchUpgradeObservation()
        }
        upgradeShutdown.checks[check] = fetch
        let result = try await withTaskCancellationHandler {
            try await fetch.value
        } onCancel: {
            fetch.cancel()
        }
        guard !upgradeWorkerClosing else { throw UpgradeRefusal.busy }
        let oneOff = result.message + " Briglia couldn't refresh the displayed update status."
        guard let generation else {
            if case .busy = store.read(now: upgradeClock()) { Self.phoneUpgradeCode("busy") }
            else { Self.phoneUpgradeCode("request_unreadable") }
            return oneOff
        }
        do {
            try store.transaction(now: upgradeClock()) { files, view in
                guard generation == view.epoch.generation else { throw UpgradeRefusal.stale }
                try files.write(UpgradeObservation.last(of: [result, view.observation].compactMap { $0 }, now: result.checkedAt) ?? result, "check.json")
            }
        } catch UpgradeRefusal.busy { Self.phoneUpgradeCode("busy"); return oneOff }
        tellNotices(result)
        checkSoonAfterFailure(result)
        sendPhoneStateChanged()
        return result.message
    }

    func tellNotices(_ result: UpgradeObservation) {
        let now = Date(timeIntervalSince1970: TimeInterval(result.checkedAt))
        _ = try? UpdateNoticeStore.transaction(.live, now: now) { setting, s in
            guard setting.enabled else { return (false, ()) }
            UpdateNotice.observeAsked(&s, result, now: now)
            return (true, ())
        }
    }

    /// The automatic check looks again soon, so a failed "Check now" doesn't stand for hours. A refused answer
    /// takes the place of what the automatic check had found.
    private func checkSoonAfterFailure(_ result: UpgradeObservation) {
        guard result.check == "failed" else { return }
        let now = Date(timeIntervalSince1970: TimeInterval(result.checkedAt))
        _ = try? UpdateNoticeStore.transaction(.live, now: now) { setting, s in
            guard setting.enabled else { return (false, ()) }
            if result.failure == "offline" { UpdateNotice.checkSoon(&s, now: now) } else { s.upgradeObservation = result }
            return (true, ())
        }
    }

    func activateUpgradeWorker(_ lease: InstanceLease, kind: String? = nil) {
        guard !upgradeWorkerClosing, AssistantProfile.isDefault, lease.held else { return }
        upgradeOwner = lease
        LiveEnrollment.register(self, kind: kind ?? lease.label)
        resumeUpgradeIntent()
    }

    var ownsUpgradeWork: Bool {
        AssistantProfile.isDefault && upgradeOwner?.held == true && !isRestoringMind && !upgradeWorkerClosing
    }

    private func checkAuthority(_ record: UpgradeIntent) -> UpgradeAuthority.Validity {
        record.validity(for: .cli) { authority in
            if adaCLIVersion.hasSuffix("-dev"), let read = upgradeValidityForTesting { return read(authority) }
            return authority.validity()
        }
    }

    private func runPendingCheck(_ expected: UpgradeIntent) async throws {
        guard ownsUpgradeWork, !Task.isCancelled else { return }
        let store = UpgradeIntentStore.live
        let now = upgradeClock()
        // A failed lock attempt after the fetch retries only the commit.
        let saved = uncommittedUpgradeCheck
        let buffered = saved?.id == expected.id && saved?.generation == expected.generation
            && saved?.attempt == expected.attempts ? saved?.result : nil
        let prior = expected.initialCheck ?? buffered
        let proceed = try store.transaction(now: now) { files, view -> Bool in
            guard var current = view.active, current.id == expected.id, current.pending,
                  current.generation == expected.generation, current.attempts == expected.attempts else { return false }
            switch checkAuthority(current) {
            case .valid: return true
            case .unknown:
                // A buffered success must be recorded even if the pairing
                // became unreadable while the lock was busy.
                guard buffered != nil, current.initialCheck == nil else { throw UpgradeRefusal.busy }
                return true
            case .revoked:
                current.finish(.revoked, code: "revoked", now: now)
                try files.save(current)
                return false
            }
        }
        guard proceed else { return }
        let result: UpgradeObservation
        if let prior { result = prior }
        else { result = try await fetchUpgradeObservation() }
        guard ownsUpgradeWork, !Task.isCancelled else { return }
        uncommittedUpgradeCheck = (expected.id, expected.generation, expected.attempts, result)
        let at = upgradeClock()
        let suspended = try store.transaction(now: at) { files, view -> Bool in
            guard var record = view.active, record.id == expected.id, record.pending,
                  record.generation == expected.generation, record.attempts == expected.attempts else { return false }
            let authority = checkAuthority(record)
            switch authority {
            case .valid: record.checked(result, now: at)
            case .unknown:
                guard result.check == "ok" else { throw UpgradeRefusal.busy }
                record.initialCheck = result
            case .revoked: record.finish(.revoked, code: "revoked", now: at)
            }
            // The intent is the commit point. Neither a lost observation
            // write nor a restart can cause another selection after this.
            try files.save(record)
            if expected.initialCheck == nil, (view.observation?.checkedAt ?? 0) <= result.checkedAt {
                try files.write(UpgradeObservation.last(of: [result, view.observation].compactMap { $0 }, now: result.checkedAt) ?? result, "check.json")
            }
            return authority == .unknown
        }
        uncommittedUpgradeCheck = nil
        tellNotices(result)
        sendPhoneStateChanged()
        if suspended { throw UpgradeRefusal.busy }
    }

    /// One owner from admission through recovery, including a replacement.
    func resumeUpgradeIntent(after failures: Int = 0) {
        guard ownsUpgradeWork else { return }
        let backoff = [2, 10, 60, 300]
        let now = upgradeClock()
        let delay: Int
        let work: UpgradeIntent?
        do {
            let view = try UpgradeIntentStore.live.startup(now: now)
            if let record = view.active, record.app?.state.terminal == false { scheduleHostWait(record) }
            scheduleUpgradeResults(view)
            guard let record = view.active, record.pending else {
                cancelPendingCheck()
                uncommittedUpgradeCheck = nil
                if let record = view.active, record.cliReady { scheduleUpgradeExecution(record) }
                else if upgradeExecution == nil { discardUpgradeStaging() }
                return
            }
            // A cancellation can be visible even when the rename's flush
            // failed. Never transfer its sleeping retry to a new intent.
            if pendingUpgradeCheck != nil, pendingUpgradeCheckID == record.id { return }
            work = record
            delay = max(0, min(14400, (record.retryAt ?? 0) - now))
        } catch {
            // Includes unresolved wipe, read failure and lock contention.
            work = nil
            delay = backoff[min(failures, backoff.count - 1)]
        }
        cancelPendingCheck()
        pendingUpgradeCheckID = work?.id
        pendingUpgradeCheck = upgradeShutdown.task { [weak self] in
            guard !Task.isCancelled else { return }
            let next = min(failures + 1, backoff.count - 1)
            if delay > 0 { await self?.waitForUpgrade(delay) }
            guard let self, !Task.isCancelled else { return }
            guard self.ownsUpgradeWork else { self.cancelPendingCheck(); return }
            var retry = work == nil ? next : 0
            if let work {
                do { try await self.runPendingCheck(work) }
                catch {
                    guard !Task.isCancelled, self.ownsUpgradeWork else { return }
                    await self.waitForUpgrade(backoff[min(failures, backoff.count - 1)])
                    retry = next
                }
            }
            guard !Task.isCancelled else { return }
            self.pendingUpgradeCheck = nil
            self.pendingUpgradeCheckID = nil
            self.resumeUpgradeIntent(after: retry)
        }
    }

    func waitForUpgrade(_ seconds: Int) async {
        if adaCLIVersion.hasSuffix("-dev"), let wait = upgradeWaitForTesting { await wait(seconds) }
        else { try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
    }
}
