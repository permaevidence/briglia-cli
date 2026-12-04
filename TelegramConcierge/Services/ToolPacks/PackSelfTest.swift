import Foundation

// MARK: - The self-test harness (plan §7.4)
//
// A pack's self-test runs against the candidate generation BEFORE
// publication, after the quarantine check (§25.6: nothing is executed while
// quarantined), as recorded worker groups under installer authority (§7.3).
// Each step runs one member of the candidate tree with fixed arguments;
// `{gen}` and `{scratch}` are replaced by the generation and a scratch
// folder. A hang (for example at a Gatekeeper prompt) is a failure of that
// step once the self-test deadline passes. The per-pack steps arrive with
// their packs (M2, M3, M5); this is the harness.

struct PackSelfTestSpec: Codable, Equatable, Sendable {
    struct Step: Codable, Equatable, Sendable {
        /// argv; argv[0] is a member path relative to the generation.
        var argv: [String]
        var expectExit: Int32 = 0
        var stdoutContains: [String] = []

        init(argv: [String], expectExit: Int32 = 0, stdoutContains: [String] = []) {
            self.argv = argv; self.expectExit = expectExit; self.stdoutContains = stdoutContains
        }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            argv = try c.decode([String].self, forKey: .argv)
            expectExit = try c.decodeIfPresent(Int32.self, forKey: .expectExit) ?? 0
            stdoutContains = try c.decodeIfPresent([String].self, forKey: .stdoutContains) ?? []
        }
    }
    var timeoutSeconds: Double
    var steps: [Step]
}

enum PackSelfTestRunner {
    struct Outcome { var seconds: Double; var failure: PackRecipeFailure? }

    static func run(_ spec: PackSelfTestSpec?, gen: URL, scratch: URL, runner: PackWorkerRunner) -> Outcome {
        let started = Date()
        guard let spec, !spec.steps.isEmpty else { return Outcome(seconds: 0, failure: nil) }
        let work = scratch.appendingPathComponent("selftest", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let deadline = started.addingTimeInterval(spec.timeoutSeconds)
        for (i, step) in spec.steps.enumerated() {
            guard let first = step.argv.first, PackStore.safeRelative(first) else {
                return Outcome(seconds: 0, failure: fail(i, ["reason": "the self-test does not name a member of the pack"]))
            }
            let exe = gen.appendingPathComponent(first).path
            let args = step.argv.dropFirst().map {
                $0.replacingOccurrences(of: "{gen}", with: gen.path).replacingOccurrences(of: "{scratch}", with: work.path)
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return Outcome(seconds: Date().timeIntervalSince(started), failure: fail(i, ["reason": "the self-test ran out of time"])) }
            let r = runner.run(PackWorkerSpec(step: "selftest-\(i)", argv: [exe] + args, cwd: work.path,
                                              env: PackRecipe.workerEnv(work.path), deadline: left, stdoutConsumer: nil, poll: nil))
            var d: [String: String] = ["stderr_tail": PackRedact.tail(r.stderrTail)]
            if !r.survivors.isEmpty {
                return Outcome(seconds: Date().timeIntervalSince(started),
                               failure: PackRecipeFailure(step: .selftest, cause: .survivors_unconfirmed,
                                                          details: ["pids": r.survivors.map { "\($0.pid)" }.joined(separator: ",")]))
            }
            switch r.end {
            case .cancelled:
                return Outcome(seconds: 0, failure: PackRecipeFailure(step: .selftest, cause: .cancelled, details: [:]))
            case .exited(let c) where c == step.expectExit:
                if let missing = step.stdoutContains.first(where: { !r.stdoutTail.contains($0) }) {
                    d["reason"] = "the output does not contain \(missing)"
                    return Outcome(seconds: Date().timeIntervalSince(started), failure: fail(i, d))
                }
            case .exited(let c):
                d["exit_code"] = "\(c)"
                return Outcome(seconds: Date().timeIntervalSince(started), failure: fail(i, d))
            case .timedOut:
                d["reason"] = "the self-test did not finish within \(Int(spec.timeoutSeconds)) s"
                return Outcome(seconds: Date().timeIntervalSince(started), failure: fail(i, d))
            case .signaled(let s):
                d["signal"] = "\(s)"
                return Outcome(seconds: Date().timeIntervalSince(started), failure: fail(i, d))
            case .aborted(let why), .notStarted(let why):
                d["reason"] = why
                return Outcome(seconds: Date().timeIntervalSince(started), failure: fail(i, d))
            }
        }
        return Outcome(seconds: Date().timeIntervalSince(started), failure: nil)
    }

    static func fail(_ i: Int, _ d: [String: String]) -> PackRecipeFailure {
        var d = d
        d["selftest_step"] = "\(i)"
        return PackRecipeFailure(step: .selftest, cause: .selftest_failed, details: d)
    }
}

/// Report tails never carry what looks like a credential.
enum PackRedact {
    static func tail(_ s: String) -> String {
        var out = s
        for pattern in ["(?i)(token|key|secret|password|authorization)[=: ]+\\S+", "sk-[A-Za-z0-9_-]{8,}", "gh[pousr]_[A-Za-z0-9]{20,}"] {
            out = out.replacingOccurrences(of: pattern, with: "<redacted>", options: .regularExpression)
        }
        return String(out.suffix(2048))
    }
}
