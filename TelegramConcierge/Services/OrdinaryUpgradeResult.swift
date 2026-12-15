import Foundation

/// Local to one ordinary command. No reservation, destination or state on
/// disk until the existing installer has a result. Both success paths know
/// the result before exec (verified placement or committed barrier).
@MainActor
final class OrdinaryUpgradeResult {
    let epoch: UpgradeGeneration
    let origin: UpgradeIntent.OrdinaryOrigin
    let started: Int
    var code = "unknown_outcome"

    init(epoch: UpgradeGeneration, origin: UpgradeIntent.OrdinaryOrigin, started: Int) {
        self.epoch = epoch
        self.origin = origin
        self.started = started
    }

    func checked(_ result: UpgradeService.CheckResult) {
        switch result {
        case .available: code = "unknown_outcome"
        case .upToDate: code = "done"
        case .noBuildForPlatform, .unsupportedPlatform: code = "no_build"
        case .manifestOlder: code = "older_feed"
        case .rollbackRefused: code = "trust_refused"
        case .failed(_, let reason): code = reason.code
        }
    }

    // Best effort, like the restart marker. A busy store, a concurrent
    // wipe or a write fault must never change the install or its replies.
    func save(now: Int, store: UpgradeIntentStore = .live) {
        do {
            try store.transaction(now: now, prune: false) { files, view in
                guard view.epoch.generation == epoch.generation, view.epoch.seed == epoch.seed else { return }
                let id = HostContext.newInstanceID()
                guard view.find(id) == nil else { return }
                var record = UpgradeIntent(id: id, generation: epoch.generation, now: started,
                                           selection: .init(), authority: .terminal)
                record.ordinaryOrigin = origin
                record.grants = []
                record.steps = [.init(kind: .cli, state: code == "done" ? .done : .failed, outcome: code)]
                record.settle(now)
                try files.save(record)
            }
        } catch { return }
    }
}
