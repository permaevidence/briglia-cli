import Foundation
import BrigliaLink

extension ConversationManager {
    func releaseDestination(managed: Bool = HostUpdates.shared.current.managed) -> UpdateNotice.Destination {
        if managed { return .init(channelKind: "host", chatId: nil, channelGeneration: 0) }
        var destination = updateNoticeDestination()
        if destination.channelKind == ChannelKind.phone.rawValue,
           let service = phoneLink, let link = service.assistantPublicKeyHex, let devices = service.pairedPhones() {
            let epoch = PhoneLinkEpoch.read()
            guard epoch != PhoneLinkEpoch.unreadableMarker, PhoneGrantEpoch.read() != PhoneLinkEpoch.unreadableMarker else { return destination }
            let wipe = service.snapshot().wipeGeneration
            destination.phones = devices.filter { !$0.updatesUI }.map {
                UpgradeAuthority.phone($0, link: link, epoch: epoch, wipe: wipe)
            }
        }
        return destination
    }
}

extension PhoneLinkService {
    /// Resolve immediately before enqueue. Never expand a stored audience,
    /// even if the same device name has since paired again.
    func updateRecipient(_ authority: UpgradeAuthority) -> LinkDevice? {
        updateRecipientState(authority).value
    }

    func updateRecipientState(_ authority: UpgradeAuthority) -> HostStored<LinkDevice> {
        guard let phones = pairedPhones() else { return .notKnown }
        guard case .phone(let key, _, let generation, let identity, let wipe, _) = authority,
              assistantPublicKeyHex == identity, snapshot().wipeGeneration == wipe,
              let device = phones.first(where: { $0.key.hex == key && $0.pairingGeneration == generation }),
              !device.updatesUI else { return .absent }
        let epoch = PhoneLinkEpoch.read()
        let grant = PhoneGrantEpoch.read()
        guard epoch != PhoneLinkEpoch.unreadableMarker, grant != PhoneLinkEpoch.unreadableMarker else { return .notKnown }
        guard authority == .phone(device, link: identity, epoch: epoch, wipe: wipe, switchEpoch: grant) else { return .absent }
        return .value(device)
    }
}

extension UpdateNoticeService {
    // A pull delivery is already durably queued when the lock opens. Each
    // retry renews its visibility under the SAME id, never its deadline.
    nonisolated static func awaitAck(_ record: inout AttemptRecord, now: Date) {
        record.state = .refused
        record.retryAfter = now.addingTimeInterval(UpdateNotice.retryWindow / Double(UpdateNotice.maxAttempts))
    }

    nonisolated static func endAttempt(_ state: inout UpdateNoticeState, _ attempt: AttemptRecord,
                                      as outcome: AttemptRecord.State, now: Date) {
        state.lastOutcome = OutcomeRecord(kind: attempt.kind, at: now, outcome: outcome, sequence: attempt.sequence)
        UpdateNotice.dropAttempt(&state, kind: attempt.kind)
    }

    nonisolated static func receiveHostReport(_ report: HostReport, now: Int, paths: UpdateNoticeStore.Paths = .live) throws {
        let date = Date(timeIntervalSince1970: Double(now))
        let ack = Set(report.notices_acked)
        try UpdateNoticeStore.transaction(paths, now: date) { setting, state in
            for record in state.attempts where record.state == .refused {
                if let id = record.hostID {
                    if date >= record.deadline || setting.generation != record.noticeGeneration {
                        endAttempt(&state, record, as: .dropped, now: date)
                    } else if ack.contains(id) {
                        endAttempt(&state, record, as: .accepted, now: date)
                    }
                } else if report.updater == "ok" {
                    // A proven chat refusal from before management is final.
                    endAttempt(&state, record, as: .dropped, now: date)
                }
            }
            return (true, ())
        }
    }

    nonisolated static func hostNotices(now: Int, paths: UpdateNoticeStore.Paths = .live) -> [[String: Any]] {
        let (setting, snapshot) = UpdateNoticeStore.snapshot(paths)
        guard setting.enabled, let state = snapshot else { return [] }
        let date = Date(timeIntervalSince1970: Double(now))
        return state.attempts.compactMap { record in
            guard let id = record.hostID, record.channelKind == "host", record.deadline > date,
                  record.noticeGeneration == setting.generation, record.domain == noticeDomain(.effective),
                  record.installedBaseline == adaCLIReleaseSequence,
                  let observed = state.domain(record.domain)?.observed,
                  observed.sequence == record.sequence, observed.contentId == record.observedContentId,
                  UpdateNotice.deliverable(state, observed, env: .init(now: date, installed: record.installedBaseline, domain: record.domain))
            else { return nil }
            let security: String
            switch ReleaseSecurity.classify(observed.security.parsed, installed: record.installedBaseline) {
            case .critical: security = "critical"
            case .recommended: security = "fixes"
            case .none: security = "none"
            case .noneKnown, .unknown: security = "unknown"
            }
            return ["id": id, "version": observed.version, "security": security]
        }
    }
}
