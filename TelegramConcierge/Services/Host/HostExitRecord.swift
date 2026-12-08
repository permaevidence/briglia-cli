import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Why a hosted Briglia ended: `<data root>/host/exit.json`, written on
/// every exit the process controls and flushed before the process ends. The
/// host reads it once the process is gone; no record then means a crash.
///
/// `reexec` is the one record written by a process that goes on living: it
/// is written just before the in-place `execv` of `/restart` or `/upgrade`
/// and removed by the new image as its first act. Found with the process
/// gone, it says the restart was interrupted (the `execv` failed, or the new
/// image died before it had started; the record cannot tell which).
///
/// A Briglia that is not hosted writes nothing here.
enum HostExitRecord {
    enum Reason: String, CaseIterable {
        case stop
        case handover
        case signal
        case pairingWait = "pairing_wait"
        case leaseHeld = "lease_held"
        case startFailed = "start_failed"
        case reexec
    }

    /// Selftests only: writes made (reason), in order.
    nonisolated(unsafe) static var writtenForTesting: [String] = []

    static func payload(reason: Reason, requestID: String?, intentCounter: Int?, detail: String?,
                        nonce: String, instanceID: String, image: Int, now: Int) -> [String: Any] {
        var out: [String: Any] = [
            "schema": 1, "nonce": nonce, "instance_id": instanceID, "image": image,
            "reason": reason.rawValue, "version": adaCLIVersion, "at": now,
        ]
        if let requestID { out["request_id"] = requestID }
        if let intentCounter { out["intent_counter"] = intentCounter }
        if let detail { out["detail"] = String(detail.prefix(300)) }
        return out
    }

    /// Writes the record (hosted only). Best effort and never throws: an
    /// exit is not held back by a record that cannot be written; the host
    /// then reads the exit as a crash, which is the safe reading.
    @discardableResult
    static func write(_ reason: Reason, requestID: String? = nil, intentCounter: Int? = nil, detail: String? = nil) -> Bool {
        guard HostContext.isHosted, let nonce = HostContext.nonce else { return false }
        let counter = intentCounter ?? HostIntent.counter
        let object = payload(reason: reason, requestID: requestID, intentCounter: counter, detail: detail, nonce: nonce,
                             instanceID: HostContext.instanceID, image: HostContext.image, now: Int(Date().timeIntervalSince1970))
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              (try? HostFiles.write(data, to: HostFiles.exit)) != nil else {
            // The host then has only the remaining evidence; the log says why.
            FileHandle.standardError.write(Data("[HostExitRecord] the exit record (\(reason.rawValue)) could not be written to \(HostFiles.exit.path)\n".utf8))
            return false
        }
        writtenForTesting.append(reason.rawValue)
        return true
    }

    /// The new image's first act: a `reexec` record of this launch is the
    /// previous image's, and the restart it announced has happened. Any
    /// other record there belongs to an earlier life and is left for the
    /// host (which ignores a record of another nonce).
    static func clearReexecAtStart() {
        // (Read and removed by the folder's descriptor: a `host` that is a
        // link is not used, and one replaced after it was opened is not
        // followed. The record removed is the record that was read: another
        // file that took its name since, or the same file rewritten in
        // place, is left alone.)
        guard HostContext.isHosted, let nonce = HostContext.nonce, let dir = try? HostDir.opened(create: false) else { return }
        let read = dir.readIdentified(HostFiles.exit.lastPathComponent)
        guard case .value(let data) = read.stored, let identity = read.identity,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["reason"] as? String == Reason.reexec.rawValue, object["nonce"] as? String == nonce else { return }
        if (try? dir.remove(HostFiles.exit.lastPathComponent, ifStill: identity, contents: data)) == nil {
            FileHandle.standardError.write(Data("[HostExitRecord] the restart record could not be removed from \(HostFiles.exit.path)\n".utf8))
        }
    }
}

/// Development builds only: makes the in-place `execv` fail, for the test of
/// an interrupted restart. Inert in a release build.
enum HostReexecSeam {
    static let failKey = "BRIGLIA_TEST_HOST_REEXEC_FAIL"
    /// Milliseconds, at most, that an in-place restart holds right before
    /// its exec; it goes on as soon as a quit is accepted (the test of a
    /// quit in front of a restart: the restart then reaches its give-way
    /// step while the process is still there).
    static let pauseKey = "BRIGLIA_TEST_HOST_REEXEC_PAUSE_MS"
    /// On the main actor, like its caller and the give-way step after it:
    /// no change of executor lies between the restart's last own step and
    /// that step.
    @MainActor
    static func pauseBeforeExec() async {
        guard RuntimeSeams.isDev, let raw = ProcessInfo.processInfo.environment[pauseKey], let ms = UInt64(raw), ms > 0, ms <= 60_000 else { return }
        FileHandle.standardError.write(Data("[HostReexecSeam] the restart is held before its exec\n".utf8))
        await HostQuit.shared.waitUntilAccepted(limitMilliseconds: ms)
    }
    static func path(_ real: String) -> String {
        guard RuntimeSeams.isDev, ProcessInfo.processInfo.environment[failKey] == "1" else { return real }
        return real + ".absent"
    }
}
