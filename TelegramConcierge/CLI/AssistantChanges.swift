import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Changes to the assistants of this computer run one at a time, whoever
/// asks: the Mac app, a phone, the menu or a chat command. Other processes
/// are kept out by the file locks of each step.
enum AssistantChanges {
    /// How long one request may take to reach a final outcome before the
    /// caller is told to try again.
    static let answerSeconds = 8.0

    /// How long one step waits for a lock that somebody else holds for a
    /// moment: a settings save, a status answer, the list for a phone.
    static let lockSeconds = 3.0

    private static let lock = NSLock()
    nonisolated(unsafe) private static var line: [UUID] = []

    /// First come, first served. Never entered twice by the same change.
    static func turn<T>(until deadline: DispatchTime, busy: Error = AssistantLifecycle.Refusal(.busy),
                        _ body: () async throws -> T) async throws -> T {
        let ticket = UUID()
        lock.withLock { line.append(ticket) }
        defer { lock.withLock { line.removeAll { $0 == ticket } } }
        while lock.withLock({ line.first != ticket }) {
            guard DispatchTime.now() < deadline else { throw busy }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return try await body()
    }

    // Set while a step is being tried. A wait inside another one only
    // reports busy: the outer step gives back the locks it took, then tries
    // again. So no wait ever holds the lock that pairing changes need.
    @TaskLocal private static var trying = false

    private static func attempt<T>(_ step: () throws -> T) throws -> T {
        try $trying.withValue(true, operation: step)
    }

    /// On a worker only. The holder may need the main actor to finish.
    @discardableResult
    static func wait<T>(seconds: Double = lockSeconds, _ step: () throws -> T) throws -> T {
        if trying { return try step() }
        let deadline = DispatchTime.now() + seconds
        while true {
            do { return try attempt(step) }
            catch { guard passing(error), DispatchTime.now() < deadline else { throw error } }
            usleep(50_000)
        }
    }

    /// The same on the main actor, which stays free between two tries.
    @MainActor @discardableResult
    static func pause<T>(seconds: Double = lockSeconds, _ step: @MainActor () throws -> T) async throws -> T {
        let deadline = DispatchTime.now() + seconds
        while true {
            do { return try attempt { try step() } }
            catch { guard passing(error), DispatchTime.now() < deadline else { throw error } }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Only what can be over in a moment. Everything else is an answer.
    static func passing(_ error: Error) -> Bool {
        switch error {
        case let error as AssistantLifecycle.Refusal: return error.code == .busy
        case let error as MachineDirectory.Failure: return error == .busy
        case let error as EnrollmentWait: return [.updating, .installation, .runtime].contains(error)
        case let error as UpgradeRefusal: return error == .busy
        case let error as UpgradeJournal.Failure: return error.reason == .busy
        case let error as PhonePrivateFile.Unknown: return error.busy
        case let error as AssistantRegistry.RegistryError: return error.isBusy
        case let error as AssistantName.Refusal: return error.isBusy
        default: return false
        }
    }
}
