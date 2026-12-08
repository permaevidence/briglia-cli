import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The one durable value that says whether Briglia should be running under
/// a host: `<data root>/host/intent.json`, guarded by `flock` on
/// `host/intent.lock`. It has two writers. The host writes `running` and
/// `stopped` by compare-and-write. A hosted Briglia writes `stopped` when it
/// accepts a stop (`HostQuit`), and only then.
///
/// `counter` only grows: every write is one generation more, also a write
/// that repeats the value already there. So a stop accepted here always
/// makes a new generation, also over an existing `stopped`, and whatever the
/// host had prepared against the old counter yields. Only the same request
/// id asking again writes nothing: that write already happened.
enum HostIntent {
    struct Record: Codable, Equatable {
        var schema: Int = 1
        var desired: String
        var counter: Int
        var writer: String
        var requestID: String?
        var at: Int

        enum CodingKeys: String, CodingKey { case schema, desired, counter, writer, requestID = "request_id", at }
    }

    static let stopped = "stopped"
    static let running = "running"

    enum StopWrite: Equatable {
        /// A new generation was written and flushed.
        case written(counter: Int)
        /// The file already carries this request id with `stopped`.
        case alreadyDone(counter: Int)
        /// Nothing durable was written. `alreadyStopped`: the file was read
        /// and says `stopped` (by someone else's request), so the stop holds
        /// anyway.
        case failed(alreadyStopped: Bool, counter: Int?)
    }

    /// Selftests only: makes the write (not the read) fail.
    nonisolated(unsafe) static var failWriteForTesting = false
    /// Selftests only: runs with the lock held, after the read and before
    /// the write (the other writer's order at the lock).
    nonisolated(unsafe) static var holdingLockForTesting: (() -> Void)?

    /// How long a writer waits for the lock. The other writer holds it for
    /// one read, one comparison and one write.
    static let lockWaitSeconds = 2.0

    static func decode(_ stored: HostStored<Data>) -> HostStored<Record> {
        switch stored {
        case .absent: return .absent
        case .notKnown: return .notKnown
        case .value(let data):
            guard let record = try? JSONDecoder().decode(Record.self, from: data), record.schema == 1,
                  record.counter >= 1, record.desired == stopped || record.desired == running else { return .notKnown }
            return .value(record)
        }
    }

    /// The intent as it is stored now (no lock: one atomic file).
    static func read() -> HostStored<Record> { decode(HostFiles.read(HostFiles.intent)) }

    /// The stored generation, for replies: nil when absent or not known.
    static var counter: Int? { read().value?.counter }

    /// Pure: what an accepted stop with `requestID` writes over `current`.
    /// nil: nothing (the same request already wrote it).
    static func stopRecord(over current: Record?, requestID: String, now: Int) -> Record? {
        if let current, current.requestID == requestID, current.desired == stopped { return nil }
        return Record(desired: stopped, counter: (current?.counter ?? 0) + 1, writer: "cli", requestID: requestID, at: now)
    }

    /// A hosted Briglia accepted a stop: read, decide and write as one step
    /// under the lock, flushed before it returns.
    static func writeStop(requestID: String, now: Int = Int(Date().timeIntervalSince1970)) -> StopWrite {
        guard (try? HostFiles.ensureDirectory()) != nil else { return .failed(alreadyStopped: false, counter: nil) }
        guard case .acquired(let lock) = ProfileFileLock.take(HostFiles.intentLock, waitSeconds: lockWaitSeconds) else {
            // Not decided under the lock: what the file says now is only a hint.
            let seen = read().value
            return .failed(alreadyStopped: seen?.desired == stopped, counter: seen?.counter)
        }
        defer { lock.release() }
        let current: Record?
        switch read() {
        case .notKnown: return .failed(alreadyStopped: false, counter: nil)
        case .absent: current = nil
        case .value(let record): current = record
        }
        holdingLockForTesting?()
        guard let next = stopRecord(over: current, requestID: requestID, now: now) else {
            return .alreadyDone(counter: current?.counter ?? 0)
        }
        do {
            if failWriteForTesting { throw CocoaError(.fileWriteUnknown) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try PrivateStorage.writeAtomically(try encoder.encode(next), to: HostFiles.intent, mode: 0o600)
            return .written(counter: next.counter)
        } catch {
            // What the file says after the failure is what the host will
            // read: a `stopped` there (the old one, or this one in place
            // with its folder not flushed) holds the stop anyway.
            let after = read().value ?? current
            return .failed(alreadyStopped: after?.desired == stopped, counter: after?.counter)
        }
    }
}
