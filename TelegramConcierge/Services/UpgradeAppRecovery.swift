import Foundation

/// A receipt key, never an intent. It can neither grant authority nor
/// restart a prerequisite. Even the optional claim comparison uses a digest.
struct RetiredAppTransaction: Codable {
    static let file = "app-receipts.json"
    let id: String
    let step: Int
    let transaction: String
    let claimDigest: String
    var outcome: String?

    init?(_ record: UpgradeIntent) {
        guard let app = record.app, let transaction = record.transactionID, let claim = record.claim,
              app.state == .authorized || app.outcome == "host_gone" else { return nil }
        id = record.id
        step = app.stepGen
        self.transaction = transaction
        claimDigest = ReleaseSecurity.digest(Data(claim.utf8))
    }

    func matches(_ receipt: HostReport.Receipt) -> Bool {
        receipt.id == id && receipt.step_gen == step && receipt.txn == transaction
            && receipt.claim.map { ReleaseSecurity.digest(Data($0.utf8)) == claimDigest } != false
    }
}

extension UpgradeIntentStore.Files {
    func retiredTransactions() throws -> [RetiredAppTransaction] {
        try read([RetiredAppTransaction].self, RetiredAppTransaction.file) ?? []
    }

    private func saveRetired(_ keys: [RetiredAppTransaction]) throws {
        guard try JSONEncoder().encode(keys).count <= 1 << 20 else { throw UpgradeRefusal.unreadable }
        try write(keys, RetiredAppTransaction.file)
    }

    /// The wipe witness (or the intent being pruned) remains in place
    /// until the replacement is durable, including on a replay after rename.
    func preserveTransaction(_ record: UpgradeIntent) throws {
        guard let key = RetiredAppTransaction(record) else { return }
        var keys = try retiredTransactions()
        if !keys.contains(where: { $0.id == key.id && $0.step == key.step && $0.transaction == key.transaction }) {
            keys.removeAll { $0.outcome != nil }
            keys.append(key)
            try saveRetired(keys)
        } else if !directory.flushReplacement(RetiredAppTransaction.file) {
            throw UpgradeIntentStore.Uncertain(operationID: nil)
        }
    }

    func validateTransactions(_ report: HostReport, in view: UpgradeIntentStore.Snapshot,
                              retired: [RetiredAppTransaction]) throws {
        for receipt in report.steps where receipt.txn == nil {
            // Null is meaningful only before authorization. A receipt for
            // another step or intent provides no evidence of authorization.
            if view.records.contains(where: {
                $0.id == receipt.id && $0.app?.stepGen == receipt.step_gen && $0.transactionID != nil
            }) || (retired + view.retiring).contains(where: { $0.id == receipt.id && $0.step == receipt.step_gen }) {
                throw HostReport.Failure.invalidReport
            }
        }
    }

    func reconcileRetired(_ keys: [RetiredAppTransaction], receipts: [HostReport.Receipt]) throws {
        var saved = keys
        var changed = false
        var matched = false
        for receipt in receipts where receipt.closesTransaction {
            guard let index = saved.firstIndex(where: { $0.matches(receipt) }) else { continue }
            matched = true
            if saved[index].outcome == nil {
                saved[index].outcome = receipt.outcome ?? receipt.state
                changed = true
            }
        }
        if changed { try saveRetired(saved) }
        else if matched && !directory.flushReplacement(RetiredAppTransaction.file) {
            throw UpgradeIntentStore.Uncertain(operationID: nil)
        }
    }
}
