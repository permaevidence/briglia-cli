import BrigliaLink
import Foundation

extension AssistantLifecycle {
    /// Invoked under registry.lock. Stage and fsync first, then serialize
    /// the last authorization check and rename with pairing changes.
    struct Publication {
        var accountBasis: String? = nil
        var mainDigest: String? = nil
        let validate: (Document) throws -> Void

        func write(_ doc: Document, _ paths: Registry.Paths) throws {
            var accounts: ProfileFileLock?
            var held = false
            defer { if held { UpgradeAuthority.publication.unlock() } }
            defer { accounts?.release() }
            try PrivateStorage.writeAtomicallyPhased(try Registry.encoded(doc), to: paths.registry, mode: 0o600) {
                try AssistantChanges.wait {
                    held = try Self.locked {
                        try validate(doc)
                        // Last, nonblocking, through activation. Never reenter
                        // KeychainHelper or another lock while holding this flock.
                        guard let accountBasis else { return }
                        let url = MachinePaths.defaultConfigRoot().appendingPathComponent("secrets.lock")
                        guard case .acquired(let lock) = ProfileFileLock.take(url, shared: true) else { throw Refusal(.busy) }
                        let main = try ProviderAccounts.view(locked: true).store
                        guard SettingsDigest.ofStore(main) == accountBasis,
                              mainDigest.map({ SettingsDigest.of(pairs: main) == $0 }) ?? true
                        else { throw Refusal(.stale) }
                        accounts = lock
                    }
                }
            }
        }

        /// The last checks under the lock that pairing changes take. It
        /// stays held for the rename only when they pass.
        static func locked(_ checks: () throws -> Void) throws -> Bool {
            guard UpgradeAuthority.publication.try() else { throw Refusal(.busy) }
            do { try checks() } catch {
                UpgradeAuthority.publication.unlock()
                throw error
            }
            return true
        }
    }

    struct Creation {
        let service: AssistantLifecycle
        let op: AssistantOperation
        let access: Access
        let journal: Journal
        let receipt: Receipt
        let selection: Selection?
        var admission: FirstAddAdmission?

        func admitted(by lock: FirstAddAdmission?) -> Creation {
            var copy = self
            copy.admission = lock
            return copy
        }

        func at(_ step: String) { service.trail.at(step) }

        func check() throws {
            try AssistantChanges.wait {
                guard let admission else { throw Refusal(.busy) }
                try admission.verify()
                try journal.verify(receipt)
                try selection?.stillCurrent()
                try service.authorize(access)
            }
        }

        func validate(_ doc: Document) throws {
            try check()
            try AssistantChanges.wait { try service.validate(op, access, doc) }
            guard doc.record(receipt.profile) == nil,
                  !doc.records.contains(where: { $0.generation == receipt.generation }) else { throw Refusal(.conflict) }
        }

        func verifyPending(_ doc: Document) throws {
            guard doc.lifecycle == receipt.witness(.adding), let row = doc.record(receipt.profile),
                  row.state == "adding", row.addingOp == receipt.transaction else { throw Refusal(.stale) }
            try validatePrior(doc)
        }

        private func validatePrior(_ candidate: Document) throws {
            var prior = candidate
            guard let index = prior.index(receipt.profile), case .create(let name, let character, _) = op.action,
                  prior.records[index].generation == receipt.generation,
                  prior.records[index].displayName.utf8.elementsEqual(name.utf8),
                  prior.records[index].character == character.rawValue else { throw Refusal(.stale) }
            prior.records.remove(at: index)
            try validate(prior)
        }

        var provisional: Publication { Publication(validate: verifyPending) }

        func activation(_ basis: String?) -> Publication {
            Publication(accountBasis: basis, mainDigest: selection?.mainDigest) { candidate in
                try service.checkpoint(.beforePublication)
                guard candidate.lifecycle == receipt.witness(.applied),
                      candidate.directory?.number == receipt.base + 1,
                      let pending = try Registry.read(service.directory.paths),
                      candidate.record(receipt.profile)?.autostart == true,
                      candidate.record(receipt.profile)?.state == "active",
                      basis != nil
                else { throw Refusal(.stale) }
                try verifyPending(pending)
                // Also resolve the new row before committing it. A child
                // whose proof of absence never landed cannot be advertised.
                let roster = try Directory.roster(candidate)
                let proposed = try service.inputs(roster)
                guard proposed.computer == access.computer,
                      !proposed.observations.contains(where: {
                          $0.identity.id == receipt.profile && $0.identity.key != nil
                      }) else { throw Refusal(.stale) }
                try check()
            }
        }
    }
}
