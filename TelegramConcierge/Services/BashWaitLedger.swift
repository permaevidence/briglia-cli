import Foundation

/// How one run waits for its background commands and checks on them.
///
/// A wait lasts at most `BashTools.maxWaitSeconds` and can be repeated without
/// limit. A run that may not wait can only keep checking, and a message from
/// the user or /stop ends a wait early anyway.
///
/// Checks that show nothing new are answered at most once a minute from the
/// third one on, so a model that keeps asking cannot burn a request every few
/// seconds. A check is never refused and never ends the turn.
///
/// Owned by ToolExecutor, one per run; not thread-safe on its own.
struct BashWaitLedger {
    enum Admission: Equatable {
        /// Wait allowed for this many seconds (requested, clamped to the cap).
        case granted(effectiveSeconds: Double)
        /// Wait refused; the reason is model-actionable wording.
        case refused(reason: String)
    }

    static func admit(requestedSeconds: Double) -> Admission {
        .granted(effectiveSeconds: min(max(requestedSeconds, 1), Double(BashTools.maxWaitSeconds)))
    }

    /// What a running command has printed so far, in bytes.
    struct Output: Equatable {
        var stdout: Int
        var stderr: Int
    }

    /// Checks without new output that are answered at once.
    static let promptChecks = 2
    static let defaultCheckSpacing: Double = 60
    nonisolated(unsafe) static var checkSpacingForTesting: Double?
    static var checkSpacing: Double { checkSpacingForTesting ?? defaultCheckSpacing }

    private var checks: [String: (output: Output, count: Int, at: ContinuousClock.Instant)] = [:]

    /// Seconds to hold a check of `handle` that would show nothing new.
    func hold(_ handle: String, _ output: Output, now: ContinuousClock.Instant = .now) -> Double {
        guard let last = checks[handle], last.output == output, last.count >= Self.promptChecks else { return 0 }
        return max(0, Self.checkSpacing - Self.seconds(last.at.duration(to: now)))
    }

    mutating func checked(_ handle: String, _ output: Output, now: ContinuousClock.Instant = .now) {
        let count = checks[handle].map { $0.output == output ? $0.count + 1 : 1 } ?? 1
        checks[handle] = (output, count, now)
    }

    mutating func forget(_ handle: String) { checks[handle] = nil }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}
