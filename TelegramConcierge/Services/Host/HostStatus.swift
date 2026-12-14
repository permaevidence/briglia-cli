import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The app-socket request `host_status`: who this Briglia is and what it is
/// doing, for a managing program. Read-only, answered by any running owner
/// (hosted or not) once the conversation manager exists and the socket's
/// request loop runs; "running" means this reply arrived.
enum HostStatus {
    /// Owned by the main actor's conversation manager for this process image.
    /// One main turn can own the slot, so a busy slot accounts for exactly
    /// one start that has yet to finish, even within a single clock second.
    struct Activity {
        private var since = Int(Date().timeIntervalSince1970)
        private var started = 0
        private var working = false

        mutating func setWorking(_ value: Bool) {
            guard value != working else { return }
            working = value
            since = Int(Date().timeIntervalSince1970)
            if working { started += 1 }
        }

        var reply: [String: Any] {
            ["state": working ? "working" : "idle",
             "since": since,
             "turns_started": started,
             "turns_finished": started - (working ? 1 : 0)]
        }
    }

    /// The kernel's start time of this process, in whole seconds since the
    /// epoch. It does not change across the in-place restart.
    static func processStartTime() -> Int? {
        #if os(macOS)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int(info.pbi_start_tvsec)
        #else
        // Start in clock ticks after boot (field 22 of /proc/self/stat),
        // plus the boot time (`btime` of /proc/stat).
        guard let stat = try? String(contentsOfFile: "/proc/self/stat", encoding: .utf8),
              let close = stat.range(of: ")", options: .backwards) else { return nil }
        let fields = stat[close.upperBound...].split(separator: " ")
        guard fields.count > 19, let ticks = Double(fields[19]),
              let boot = (try? String(contentsOfFile: "/proc/stat", encoding: .utf8))?
                .split(separator: "\n").first(where: { $0.hasPrefix("btime ") })?.split(separator: " ").last.flatMap({ Int($0) }) else { return nil }
        let hertz = Double(sysconf(Int32(_SC_CLK_TCK)))
        guard hertz > 0 else { return nil }
        return boot + Int(ticks / hertz)
        #endif
    }

    @MainActor
    static func reply(manager: ConversationManager) -> [String: Any] {
        var out: [String: Any] = [
            "host_api": HostContext.apiVersion,
            "version": adaCLIVersion,
            "sequence": adaCLIReleaseSequence,
            "instance_id": HostContext.instanceID,
            "image": HostContext.image,
            "pid": Int(getpid()),
            "start_time": processStartTime().map { $0 as Any } ?? HostStoredState.notKnown,
            "data_root": StoragePaths.dataRoot.path,
            "mode": manager.runMode == .full ? "full" : "setup",
            "task": ["active": manager.hostTaskActive],
            "activity": manager.hostActivity.reply,
            "admission": HostQuit.shared.accepted ? "closing" : "open",
        ]
        out["owner"] = [
            "kind": HostContext.ownerKind.rawValue,
            "nonce": HostContext.nonce.map { $0 as Any } ?? NSNull(),
            "tty": isatty(STDIN_FILENO) != 0 || isatty(STDOUT_FILENO) != 0,
        ] as [String: Any]
        switch HostIntent.read() {
        case .absent: out["intent_counter"] = 0
        case .value(let record): out["intent_counter"] = record.counter
        case .notKnown: out["intent_counter"] = HostStoredState.notKnown
        }

        let settings = HostStoredState.settings()
        // The phones: the running link when it can say, else stored state.
        // A link that is not there, or that found no key, says nothing:
        // what it could not read may be what is missing (the stored state,
        // read strictly, tells absence from a failed read).
        let phones: HostStored<[String]>
        if let link = manager.phoneLink, link.snapshot().pause != .noKey, let entries = manager.pairedPhoneEntries() {
            phones = .value(entries.map(\.name))
        } else if let store = settings.value {
            phones = HostStoredState.pairedPhoneNames(store)
        } else {
            phones = .notKnown
        }
        var pairing: [String: Any] = ["open": false, "serial": 0, "expires_at": NSNull()]
        // A code whose number this image does not know (made before an
        // in-place restart) cannot be shown by anyone: not open.
        if let link = manager.phoneLink, link.snapshot().pairingOpen, link.openOfferSerial != 0 {
            pairing = ["open": true, "serial": link.openOfferSerial,
                       "expires_at": link.openOfferExpiresAt.map { $0 as Any } ?? NSNull()]
        }
        out["channels"] = [
            "telegram": settings.value.map { HostStoredState.telegramConfigured($0) as Any } ?? HostStoredState.notKnown,
            "phones_paired": phones.value.map { $0.count as Any } ?? HostStoredState.notKnown,
            "phone_switch_saved": settings.value.map { (PhoneAppSwitch.parse($0[KeychainHelper.phoneAppEnabledKey]) ?? PhoneAppSwitch.defaultOn) as Any }
                ?? HostStoredState.notKnown,
            "phone_switch_running": PhoneAppSwitch.effective(),
            "pairing": pairing,
        ] as [String: Any]
        out["keep_awake"] = KeepAwake.statusBlock(settings: settings)
        // (0.2.80) This running owner's own capabilities (an older owner may
        // still run until it restarts): what a managing program shows.
        // Safety does not depend on it: an older owner refuses
        // `unpair_checked` and the attempt-named sign-in actions.
        out["capabilities"] = SetupAPICore.capabilities
        out["updates"] = UpgradeStatus(now: manager.upgradeClock(), blocked: manager.isRestoringMind).host
        // The landing folder (~/Documents/Briglia), as this owner's own check
        // last found it: available, waiting (macOS is asking), not_allowed,
        // not_known (not back yet, or another failure, in landing_reason).
        let landing = LandingAccess.shared.hostReply
        out["landing"] = landing.value
        out["landing_reason"] = landing.reason.map { $0 as Any } ?? NSNull()
        out["assistants"] = [
            "registry": HostStoredState.json(HostStoredState.registryPresent(), absent: false),
            "supervisor": HostStoredState.json(HostStoredState.supervisorRunning(), absent: false),
        ] as [String: Any]
        out["display"] = HostStoredState.display(settings: settings, phones: phones)
        out["email"] = HostStoredState.email(settings)
        return out
    }
}
