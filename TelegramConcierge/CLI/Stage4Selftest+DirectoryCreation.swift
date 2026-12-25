import BrigliaLink
import Foundation

extension Stage4Harness {
    func directoryCreationSection() async throws {
        let paths = AssistantRegistry.Paths.live
        let settings = HostStoredState.settingsFile
        let fm = FileManager.default
        guard [paths.root, paths.machine, settings, StoragePaths.dataRoot].allSatisfy({
            $0.path.contains(Stage4Selftest.rootPrefix)
        }), !AssistantRegistry.exists(), case .absent = HostFiles.read(settings) else {
            throw MachineDirectory.Failure.unavailable
        }
        let home = scratch("creation-work")
        let work = home.appendingPathComponent("keep")
        let keep = Data("keep".utf8)
        try keep.write(to: work)
        let config = AssistantProfile.extraConfigRoot("probe")
        let data = AssistantProfile.extraDataRoot("probe")
        func absent() -> Bool { !fm.fileExists(atPath: config.path) && !fm.fileExists(atPath: data.path) }
        func begin() throws -> ProfileProvisioning.PendingAdd {
            try ProfileProvisioning.beginAdd(name: "probe", displayName: "Office", homeFolder: home, character: .verdi)
        }
        let directory = MachineDirectory()
        let solo = try directory.prepare()
        let first = solo.members[0]
        try directory.edit(first, revision: solo.revision, character: .hugo)
        let pending = try begin()
        let doc = try AssistantRegistry.read(paths)
        check("first add establishes missing settings and keeps the solo generation and both characters",
              fm.fileExists(atPath: settings.path) && doc?.record("default")?.generation == first.generation
                && doc?.record("default")?.character == "hugo" && doc?.record("probe")?.character == "verdi"
                && doc?.record("probe")?.addingOp == pending.op)
        let child = ["--profile", "probe", "__profile-init"]
        let invalid = runChild(child, stdin: #"{"account_basis":false,"secrets":{"assistant_name":"Office"}}"#,
                               extra: pending.admissionEnvironment)
        check("a malformed account basis cannot fall through to a settings write",
              invalid.status == 2 && !fm.fileExists(atPath: config.appendingPathComponent("secrets.json").path))
        check("undo before init keeps work and permits the same ID again",
              pending.rollback() && absent() && !AssistantRegistry.exists() && (try? Data(contentsOf: work)) == keep)

        let original = try Data(contentsOf: settings)
        let damaged = Data(#"{"a":"one","a":"two"}"#.utf8)
        try damaged.write(to: settings)
        check("duplicate settings keys refuse first publication without rewriting the store",
              (try? begin()) == nil && absent() && !AssistantRegistry.exists() && (try? Data(contentsOf: settings)) == damaged)
        try original.write(to: settings)
        try await AssistantControl.create(.init(profile: "probe", displayName: "Office", homeFolder: home, character: .verdi))
        let active = try directory.status()
        check("child initialization and activation keep provider bindings and the requested assignment",
              active.members.map(\.character) == [.hugo, .verdi] && active.members[0].generation == first.generation
                && secrets("probe")[ProviderAccounts.bindingKey] != nil)
        let current = try Data(contentsOf: settings)
        try fm.removeItem(at: settings)
        let missing = try? ProfileProvisioning.beginAdd(name: "coder", displayName: "Coder", homeFolder: home)
        check("an existing registry never bootstraps a missing main settings file",
              missing == nil && !fm.fileExists(atPath: settings.path) && (try? directory.status()) == active)
        missing?.rollback()
        try current.write(to: settings)

        // Simulate a pre-directory installation, including a surviving inbox.
        guard var legacy = try AssistantRegistry.read(paths) else { throw MachineDirectory.Failure.unavailable }
        legacy.directory = nil
        for i in legacy.records.indices { legacy.records[i].character = nil }
        legacy.records[1].inbox.current = AssistantRegistry.digest(.inbox, "office@example.test")
        try AssistantRegistry.write(legacy, paths)
        func add() throws -> ProfileProvisioning.PendingAdd {
            try ProfileProvisioning.beginAdd(name: "coder", displayName: "Coder", homeFolder: home)
        }
        let extra = AssistantProfile.extraConfigRoot("coder")
        let extraData = AssistantProfile.extraDataRoot("coder")
        let previous = PrivateStorage.failRenameForTesting
        defer { PrivateStorage.failRenameForTesting = previous }
        PrivateStorage.failRenameForTesting = { $0 == paths.registry.standardizedFileURL.path }
        let failed = try? add()
        PrivateStorage.failRenameForTesting = previous
        check("failed publication on an existing registry preserves legacy rows and removes only new roots",
              failed == nil && (try? AssistantRegistry.read(paths)) == legacy && !fm.fileExists(atPath: extra.path)
                && !fm.fileExists(atPath: extraData.path) && (try? Data(contentsOf: work)) == keep)
        failed?.rollback()
        let provisional = try add()
        let assigned = try AssistantRegistry.read(paths)?.record("coder")?.character
        let rolledBack = provisional.rollback()
        check("legacy automatic assignment is reversible until activation",
              assigned == "tofu" && rolledBack && (try? AssistantRegistry.read(paths)) == legacy)

        let replacedStore = AssistantProfile.extraConfigRoot("w1").appendingPathComponent("secrets.json")
        let fault = ProfileProvisioning.activateFaultForTesting
        defer { ProfileProvisioning.activateFaultForTesting = fault }
        ProfileProvisioning.activateFaultForTesting = { try keep.write(to: replacedStore, options: .atomic) }
        let result = try? await AssistantControl.create(.init(profile: "w1", displayName: "Study", homeFolder: home))
        ProfileProvisioning.activateFaultForTesting = fault
        check("a replaced child store survives failed activation without committing a legacy migration",
              result == nil && (try? Data(contentsOf: replacedStore)) == keep
                && (try? AssistantRegistry.read(paths)) == legacy && (try? Data(contentsOf: work)) == keep)

        let next = try add()
        let unexpected = extraData.appendingPathComponent("keep")
        let metadata = AssistantProfile.metadataURL("coder")
        try keep.write(to: unexpected)
        try keep.write(to: metadata, options: .atomic)
        check("changed metadata blocks activation and survives rollback with unexpected files",
              (try? next.activate(autostart: false)) == nil && !next.rollback()
                && (try? AssistantRegistry.read(paths)) == legacy && (try? Data(contentsOf: metadata)) == keep
                && (try? Data(contentsOf: unexpected)) == keep && (try? Data(contentsOf: work)) == keep)

        let last = try ProfileProvisioning.beginAdd(name: "work", displayName: "Work", homeFolder: home)
        guard var replaced = try AssistantRegistry.read(paths) else { throw MachineDirectory.Failure.unavailable }
        replaced.records[0].generation = "00000000-0000-4000-8000-000000000001"
        try AssistantRegistry.write(replaced, paths)
        check("a changed main generation blocks activation and destructive rollback",
              (try? last.activate(autostart: false)) == nil && !last.rollback()
                && (try? AssistantRegistry.read(paths)) == replaced && AssistantProfile.readMetadata("work") != nil)
    }
}
