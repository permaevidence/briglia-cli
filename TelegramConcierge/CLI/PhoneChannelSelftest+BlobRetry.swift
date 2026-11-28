import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11, part of `host-blobs`: a failed DELETE of an upload backs off
// (PhoneBlobs.deleteRetries). Before S11 the tick, which runs on every link
// tick (1 s in production), asked the host again at every pass. Here one
// PhoneBlobs is driven by hand against a fake host on loopback, with a time
// the checks move (the host checks the authorizations against the same time).

extension PhoneChannelSelftest {
    final class BlobRetryTime: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds = Int64(Date().timeIntervalSince1970)
        var now: Int64 { lock.withLock { seconds } }
        func advance(_ by: Int64) { lock.withLock { seconds += by } }
        func set(_ to: Int64) { lock.withLock { seconds = to } }
        /// (BD7) The time now, and 30 seconds pass (a host that takes 30
        /// seconds to answer).
        func slowNow() -> Int64 { lock.withLock { defer { seconds += 30 }; return seconds * 1_000 } }
    }

    @MainActor static func hostBlobDeleteBackoff(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let time = BlobRetryTime()
        let host = FakeBlobHost(loop: group.next(), now: { time.now })
        guard (try? await host.start()) != nil else {
            log.check("SETUP-BD0 the fake host started", false)
            return
        }
        defer { Task { await host.stop() } }
        let client = BlossomClient(endpoint: { try? BlobEndpoint(loopback: $0) }, group: group)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-s11-blobretry-\(getpid())")
        try? FileManager.default.removeItem(at: scratch)
        try? PrivateStorage.ensureDirectory(scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let blobs = PhoneBlobs(directory: scratch)
        func nowMS() -> Int64 { time.now * 1_000 }
        var failing = FakeBlobHost.Faults()
        failing.failDeletes = true

        func upload(_ seed: UInt8, mid: String) async -> String? {
            var entropy = SystemEntropy()
            let plain = (0..<3_000).map { UInt8((($0 * 13) + Int(seed)) & 0xff) }
            guard let sealed = try? BlobCipher.seal(plain, entropy: &entropy),
                  case .success(.uploaded) = await blobs.send(sealed, mid: mid, hosts: [host.base], client: client, now: nowMS) else { return nil }
            return sealed.storedSHA256
        }
        func tries(_ sha: String) -> Int { host.requests.filter { $0.method == "DELETE" && $0.path.contains(sha) }.count }
        func passes(_ count: Int, owed: Set<String>, on store: PhoneBlobs? = nil) async {
            for _ in 0..<count {
                await (store ?? blobs).tick(owes: { owed.contains($0) }, presentOwer: { _ in false }, client: client, now: nowMS)
            }
        }
        func kept(_ sha: String) -> Bool { blobs.known?.contains { $0.sha == sha } == true }

        // BD1: no phone owes the file; every DELETE fails; 50 passes with no
        // time passing ask the host once.
        guard let first = await upload(1, mid: "bd1") else {
            log.check("SETUP-BD1 a file uploaded to the fake host", false)
            return
        }
        host.faults = failing
        await passes(50, owed: [])
        log.check("BD1 a DELETE that failed is not asked again at every tick: 50 passes with no time passing send one DELETE, and the record stays",
                  tries(first) == 1 && kept(first), "\(tries(first)) DELETEs, kept \(kept(first))")

        // BD2: the backoff, 1 min, 5 min, 30 min, 2 h, 12 h, then every 12 h.
        var seen: [Int] = []
        for step: Int64 in [59, 1, 299, 1, 1_799, 1, 7_199, 1, 43_199, 1, 43_199, 1] {
            time.advance(step)
            await passes(3, owed: [])
            seen.append(tries(first))
        }
        log.check("BD2 a failed DELETE is tried again 1 minute, 5 minutes, 30 minutes, 2 hours and 12 hours after the 1st to 5th failure, then every 12 hours (never a second early)",
                  seen == [1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7], "\(seen)")

        // BD3: past the horizon (when a record no phone owes is let go), one
        // DELETE goes out whatever the backoff says, then the record goes.
        // (Ten seconds before the horizon the schedule's DELETE goes out and
        // fails, so at the horizon its next retry is 12 hours away.)
        guard let firstUpload = blobs.known?.first(where: { $0.sha == first })?.uploads.first else {
            log.check("BD3p the upload is known", false)
            return
        }
        let horizon = firstUpload.at / 1_000 + PhoneBlobs.deleteHorizonSeconds + 1
        time.advance(horizon - 11 - time.now)
        await passes(3, owed: [])
        let scheduled = tries(first)
        time.advance(11)
        let retry = blobs.deleteRetries.first { $0.key.hasPrefix(first + "/") }?.value
        let notDue = (retry?.next ?? 0) > nowMS() && kept(first)
        let beforeFinal = tries(first)
        await passes(5, owed: [])
        log.check("BD3 past the horizon one DELETE goes out although its retry time has not come (exactly one), and the record no phone owes is let go",
                  scheduled == 8 && notDue && tries(first) == beforeFinal + 1 && !kept(first),
                  "scheduled \(scheduled) not due \(notDue) \(beforeFinal)→\(tries(first)) kept \(kept(first))")

        // BD4: a phone still owes the file; past 72 hours the sweep's DELETE
        // backs off the same way (before S11: at every tick, for as long as
        // the entry stays in the outgoing log).
        host.faults = FakeBlobHost.Faults()
        guard let owed = await upload(2, mid: "bd4") else {
            log.check("SETUP-BD4 a second file uploaded", false)
            return
        }
        host.faults = failing
        await passes(5, owed: ["bd4"])
        let young = tries(owed)
        time.advance(PhoneBlobs.sweepSeconds + 1)
        await passes(50, owed: ["bd4"])
        let swept = tries(owed)
        time.advance(60)
        await passes(3, owed: ["bd4"])
        let again = tries(owed)
        log.check("BD4 a phone still owes the file: nothing before 72 hours; past 72 hours 50 passes with no time passing send one DELETE, the next one a minute later; the record stays",
                  young == 0 && swept == 1 && again == 2 && kept(owed), "young \(young) swept \(swept) again \(again) kept \(kept(owed))")

        // BD5: a DELETE that succeeds after failures ends the retries.
        host.faults = FakeBlobHost.Faults()
        time.advance(300)
        await passes(3, owed: ["bd4"])
        let succeeded = host.requests.filter { $0.method == "DELETE" && $0.path.contains(owed) && $0.status == 200 }.count
        let gone = blobs.known?.first { $0.sha == owed }?.uploads.allSatisfy(\.gone) == true
        let afterSuccess = tries(owed)
        host.faults = failing
        for _ in 0..<3 {
            time.advance(43_201)
            await passes(3, owed: ["bd4"])
        }
        log.check("BD5 a DELETE that succeeds after failures ends them: the upload is marked gone, its retry time is forgotten, and no DELETE follows in the next 36 hours",
                  succeeded == 1 && gone && afterSuccess == 3 && tries(owed) == 3
                      && !blobs.deleteRetries.keys.contains { $0.hasPrefix(owed + "/") },
                  "succeeded \(succeeded) gone \(gone) \(afterSuccess)→\(tries(owed))")

        // BD6: the retry times are memory: after a restart (a new PhoneBlobs
        // over the same files) one DELETE per upload and host goes out at
        // once, then the backoff starts again.
        host.faults = FakeBlobHost.Faults()
        guard let third = await upload(3, mid: "bd6") else {
            log.check("SETUP-BD6 a third file uploaded", false)
            return
        }
        host.faults = failing
        time.advance(PhoneBlobs.sweepSeconds + 1)
        await passes(5, owed: ["bd6"])
        let beforeRestart = tries(third)
        let restarted = PhoneBlobs(directory: scratch)
        await passes(20, owed: ["bd6"], on: restarted)
        let atRestart = tries(third)
        time.advance(59)
        await passes(3, owed: ["bd6"], on: restarted)
        let early = tries(third)
        time.advance(1)
        await passes(3, owed: ["bd6"], on: restarted)
        log.check("BD6 after a restart one DELETE per upload and host goes out at once (the retry times were memory), then the backoff starts again at 1 minute",
                  beforeRestart == 1 && atRestart == 2 && early == 2 && tries(third) == 3,
                  "\(beforeRestart) → restart \(atRestart) → 59 s \(early) → 60 s \(tries(third))")
        // BD7 (Codex S11 round 1 note): the retry time counts from when the
        // failed DELETE came back, not from when its pass began: a host
        // that takes 30 seconds to refuse is asked again a minute after
        // its refusal (at 90 s), not at 60 s.
        host.faults = FakeBlobHost.Faults()
        let slowDirectory = scratch.appendingPathComponent("bd7")
        try? PrivateStorage.ensureDirectory(slowDirectory)
        let slowStore = PhoneBlobs(directory: slowDirectory)
        var entropy7 = SystemEntropy()
        let plain7 = (0..<3_000).map { UInt8((($0 * 17) + 7) & 0xff) }
        guard let sealed7 = try? BlobCipher.seal(plain7, entropy: &entropy7),
              case .success(.uploaded) = await slowStore.send(sealed7, mid: "bd7", hosts: [host.base], client: client, now: nowMS) else {
            log.check("SETUP-BD7 a file uploaded", false)
            return
        }
        let slowSHA = sealed7.storedSHA256
        host.faults = failing
        let start = time.now
        await slowStore.tick(owes: { _ in false }, presentOwer: { _ in false }, client: client, now: { time.slowNow() })
        let firstTry = tries(slowSHA)
        time.set(start + 75)
        await slowStore.tick(owes: { _ in false }, presentOwer: { _ in false }, client: client, now: nowMS)
        let at75 = tries(slowSHA)
        time.set(start + 91)
        await slowStore.tick(owes: { _ in false }, presentOwer: { _ in false }, client: client, now: nowMS)
        let at91 = tries(slowSHA)
        log.check("BD7 a host that takes 30 seconds to refuse a DELETE is asked again a minute after its refusal: not at 75 seconds from the pass's start, then at 91",
                  firstTry == 1 && at75 == 1 && at91 == 2, "first \(firstTry) at75 \(at75) at91 \(at91)")
        host.faults = FakeBlobHost.Faults()
    }
}
