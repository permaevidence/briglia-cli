import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension Stage4Harness {
    private typealias Directory = MachineDirectory
    private typealias Registry = AssistantRegistry

    func directorySection() async throws {
        let paths = Registry.Paths.live
        guard paths.root.path.contains(Stage4Selftest.rootPrefix), paths.machine.path.contains(Stage4Selftest.rootPrefix),
              StoragePaths.configRoot.path.contains(Stage4Selftest.rootPrefix), !Registry.exists(paths) else {
            throw Directory.Failure.unavailable
        }
        let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let other = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let directory = Directory(readMain: { .value(main) })
        let inputs = Directory.Inputs(computer: main, name: "Desk", creation: .unavailable)
        let fm = FileManager.default
        unsetenv(AssistantProfile.experimentalKey)
        defer { setenv(AssistantProfile.experimentalKey, "1", 1) }
        // The first setup's own save, before anything exists.
        let choice = try await SettingsCapture.prepareThrowing(origin: "setup-api", label: "Assistant") {
            try AssistantName.set("Zenzero", character: .ginger)
        }.change
        let untouched = !fm.fileExists(atPath: paths.firstAssistant.path)
        let chosen = await SettingsWriter(host: nil).commit(try PreparedChange.decode(choice.encoded()), policy: .immediate)
        let shown = try directory.build(inputs)
        check("D0 setup saves the first name and character together, and the phone's list shows them",
              untouched && chosen.state == .applied && AssistantName.current() == "Zenzero"
                && shown.entries.count == 1 && shown.entries[0].name == "Zenzero" && shown.entries[0].character == .ginger)
        let again = try await SettingsCapture.prepareThrowing(origin: "setup-api", label: "Assistant") {
            try AssistantName.set("Zenzero", character: .tofu)
        }.change
        let recast = await SettingsWriter(host: nil).commit(again, policy: .immediate)
        check("D0a a different character with the same name is saved too",
              recast.state == .applied && (try? directory.status())?.members.first?.character == .tofu)
        try fm.removeItem(at: paths.firstAssistant)
        try KeychainHelper.delete(key: KeychainHelper.assistantNameKey)
        check("D1 status never provisions a solo identity",
              (try? directory.status()) == nil && !fm.fileExists(atPath: paths.firstAssistant.path))
        let first = try directory.prepare()
        let initial = try directory.build(inputs)
        check("D2 standalone main has a durable character without coordination or a link",
              first.members.count == 1 && first.members[0].name == "Bree" && first.members[0].character == .bree
                && first == (try? Directory().status()) && !CoordinationMode.active && !Registry.exists()
                && Registry.inboxScope(profile: "default", configuredInbox: nil) == .all)
        check("D3 no service gives unknown activity and unavailable creation",
              !initial.canCreate && initial.reason == .unavailable && initial.entries[0].state == .unknown)
        let saved = try Data(contentsOf: paths.firstAssistant)
        let noLink = try? Directory().build(inputs)
        var absent = false
        if case .absent = PhoneLinkKeyStore.mainPublicIdentity() { absent = true }
        let broken = Directory(readMain: { .unreadable })
        check("D4 no key, unreadable key or different computer cannot produce a directory or a new key",
              noLink == nil && absent && (try? broken.build(inputs)) == nil
                && (try? directory.build(.init(computer: other, name: "Desk", creation: .available))) == nil
                && (try? Data(contentsOf: paths.firstAssistant)) == saved)
        let revision = try directory.edit(first.members[0], revision: first.revision, name: "Studio 🌙", character: .mango)
        let renamed = try directory.build(inputs)
        check("D5 solo edit keeps the identity and the ordinary persona store",
              renamed.revision == revision && revision > initial.revision && renamed.entries[0].identity == initial.entries[0].identity
                && renamed.entries[0].character == .mango && AssistantName.current() == "Studio 🌙" && !CoordinationMode.active)
        var active = inputs
        active.observations = [.init(identity: initial.entries[0].identity, state: .working)]
        let working = try directory.build(active)
        check("D6 activity changes alone leave the revision unchanged",
              working.revision == renamed.revision && working.entries[0].state == .working)
        let gated = try directory.build(.init(computer: main, name: "Desk", creation: .updateHost))
        let reopened = try directory.build(inputs)
        check("D6a creation capabilities and their reversal advance configuration",
              gated.reason == .updateHost && gated.revision > working.revision && reopened.revision > gated.revision)
        let written = try Data(contentsOf: paths.firstAssistant)
        let moved = try directory.build(.init(computer: main, name: "Studio di Anna", creation: .unavailable))
        check("D6b a new computer name arrives with the next list and changes nothing else",
              moved.name == "Studio di Anna" && reopened.name == "Desk" && moved.revision == reopened.revision
                && moved.computer == reopened.computer && moved.entries == reopened.entries
                && (try? Data(contentsOf: paths.firstAssistant)) == written)
        computerNames()
        setenv(AssistantProfile.experimentalKey, "1", 1)

        let home = scratch("directory-home")
        let renameFault = PrivateStorage.failRenameForTesting
        PrivateStorage.failRenameForTesting = { $0 == paths.registry.standardizedFileURL.path }
        let failedAdd = try? ProfileProvisioning.beginAdd(name: "probe", displayName: "First try", homeFolder: home)
        PrivateStorage.failRenameForTesting = renameFault
        check("D7a a failed registry publication removes only the newly created private roots",
              failedAdd == nil && !Registry.exists() && (try? directory.status())?.members.first?.character == .mango
                && !fm.fileExists(atPath: AssistantProfile.extraConfigRoot("probe").path)
                && !fm.fileExists(atPath: AssistantProfile.extraDataRoot("probe").path))
        failedAdd?.rollback()
        let collision = try? ProfileProvisioning.beginAdd(name: "probe", displayName: "Anything", homeFolder: home,
                                                           character: .mango)
        check("D7 a reserved character is refused before publishing or provisioning",
              collision == nil && !Registry.exists() && !fm.fileExists(atPath: AssistantProfile.extraConfigRoot("probe").path))
        collision?.rollback()
        let pending = try ProfileProvisioning.beginAdd(name: "probe", displayName: "任意", homeFolder: home,
                                                       character: .bree)
        check("D8 no complete directory during provisional add", (try? directory.status()) == nil)
        pending.rollback()
        check("D9 first add rollback leaves solo untouched", !Registry.exists() && (try? directory.build(inputs)) == reopened)
        try await AssistantControl.create(.init(profile: "probe", displayName: "任意", homeFolder: home,
                                                copyKeys: false, character: .bree))
        let added = try directory.build(inputs)
        check("D10 first activation adopts the original main generation and character",
              added.revision > reopened.revision && added.entries.count == 2 && added.entries.first == renamed.entries.first
                && added.entries.last?.name == "任意" && added.entries.last?.character == .bree)
        let before = try Data(contentsOf: paths.registry)
        let roster = try directory.status()
        PrivateStorage.failRenameForTesting = { $0 == paths.registry.standardizedFileURL.path }
        let failedPublication = try? directory.edit(roster.members[0], revision: roster.revision,
                                                    name: "Do not publish", character: .ginger)
        PrivateStorage.failRenameForTesting = renameFault
        check("D11a a failed registry edit leaves the previous name and assignment",
              failedPublication == nil && AssistantName.current() == "Studio 🌙" && (try? Data(contentsOf: paths.registry)) == before)
        let refuse = try? directory.edit(roster.members[0], revision: roster.revision, name: "Not saved", character: .bree)
        let fail = try? AssistantName.set("Also not saved", mode: .assistant, save: { _ in throw Directory.Failure.unavailable })
        check("D11 conflict and failed name mirror both leave the whole edit uncommitted",
              refuse == nil && fail == nil && AssistantName.current() == "Studio 🌙" && (try? Data(contentsOf: paths.registry)) == before)
        let prepared = try await SettingsCapture.prepareThrowing(origin: "setup-api", label: "Assistant") {
            try AssistantName.set("Library")
        }.change
        check("D12 preparation never reserves or changes a name", (try? Data(contentsOf: paths.registry)) == before)
        let writer = SettingsWriter(host: nil)
        var stale = prepared
        stale.id = UUID().uuidString
        stale.nameGeneration = roster.members[1].generation
        let rejected = await writer.commit(stale, policy: .immediate)
        check("D12a a prepared name cannot commit against a different generation",
              rejected.state == .refused && (try? Data(contentsOf: paths.registry)) == before && AssistantName.current() == "Studio 🌙")
        let committed = await writer.commit(prepared, policy: .immediate)
        let changed = try directory.build(inputs)
        check("D13 committed rename updates the reservation and keeps the character",
              committed.state == .applied && changed.entries[0].name == "Library" && changed.entries[0].character == .mango
                && changed.revision > added.revision && AssistantName.current() == "Library")
        let combined = try await SettingsCapture.prepareThrowing(origin: "setup-api", label: "Assistant") {
            try AssistantName.set("Casa")
            try IdentityChange.apply(kind: .inbox, rawValue: "assistant@example.test") {
                try KeychainHelper.save(key: KeychainHelper.agentMailInboxAddressKey, value: "assistant@example.test")
            }
        }.change
        let both = await writer.commit(combined, policy: .immediate)
        let mainRow = try Registry.read(paths)?.record("default")
        check("D13a one settings batch commits name and reservation together",
              both.state == .applied && mainRow?.displayName == "Casa" && mainRow?.activeTx.isEmpty == true
                && mainRow?.inbox.current == Registry.digest(.inbox, "assistant@example.test"))

        var hooks = ProfileLifecycle.Hooks()
        hooks.disableUnit = { _ in }
        hooks.removePreferences = { _ in }
        let old = roster.members[1]
        let frozen = try AssistantIdentity(id: old.id, generation: old.generation, key: other)
        var keyed = inputs
        keyed.observations = [.init(identity: frozen, state: .off)]
        let noExtraKey = try directory.build(inputs)
        let off = try directory.build(keyed)
        check("D14 offline key discovery advances configuration", off.revision > noExtraKey.revision && off.entries[1].identity == frozen)
        check("D15 main cannot be removed",
              (try? ProfileLifecycle.remove(name: "default", confirmedGeneration: first.members[0].generation, hooks: hooks)) == nil)
        hooks.afterPublish = { [weak self] in
            self?.check("D16 no deletion inferred from removing", (try? directory.status()) == nil)
        }
        try ProfileLifecycle.remove(name: old.id, confirmedGeneration: old.generation, hooks: hooks)
        let removed = try directory.build(inputs)
        check("D17 committed removal releases one character, keeping main and the files",
              removed.revision > off.revision && removed.entries.count == 1 && fm.fileExists(atPath: home.path))
        try ProfileProvisioning.add(name: old.id, displayName: old.name, homeFolder: home, character: old.character)
        let replacement = try directory.build(inputs)
        check("D18 reused ID and name get a new generation without inheriting the old link",
              replacement.revision > removed.revision && replacement.entries[1].identity.generation != old.generation
                && replacement.entries[1].identity.key == nil && (try? directory.build(keyed)) == nil
                && (try? directory.edit(old, revision: replacement.revision, character: .hugo)) == nil
                && (try? ProfileLifecycle.remove(name: old.id, confirmedGeneration: old.generation, hooks: hooks)) == nil)
        try legacyDirectoryChecks(main, other)
    }

    private func computerNames() {
        func shown(_ given: String?, _ host: String = "") -> String { ComputerName.shown(given: given, host: host) }
        check("D6c the computer's own name comes first, then its host name, then the kind of computer",
              shown("Anna’s Mac mini", "annas-mini.local") == "Anna’s Mac mini" && shown(nil, "raspberrypi") == "raspberrypi"
                && shown(" \n", "box.home.example") == "box" && shown(nil, "localhost.localdomain") == ComputerName.fallback
                && shown("", "") == ComputerName.fallback)
        let long = shown(String(repeating: "👩‍👩‍👧‍👦", count: 60))
        check("D6d every name fits the list: one line, no hidden characters, limited in length",
              shown("  Casa\n\tal  mare\u{202E}\u{0} ") == "Casa al mare" && shown(String(repeating: "a", count: 90)).count == 40
                && [long, shown("a\u{2028}b"), ComputerName.current].allSatisfy { name in
                    !name.isEmpty && name.count <= 40 && name.utf8.count <= 256 && !name.contains(where: \.isNewline)
                        && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
                        && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                })
        check("D6e the pretty host name is read with and without quotes, and may be missing",
              ComputerName.pretty("CHASSIS=desktop\nPRETTY_HOSTNAME=\"Lab \\\"One\\\"\"\n") == "Lab \"One\""
                && ComputerName.pretty("PRETTY_HOSTNAME=Garage") == "Garage"
                && ComputerName.pretty("ICON_NAME=computer\n") == nil && ComputerName.pretty("") == nil)
    }

    private func legacyDirectoryChecks(_ main: LinkPublicKey, _ other: LinkPublicKey) throws {
        let paths = Registry.Paths(root: scratch("legacy-directory"))
        let dir = Directory(paths: paths, readName: { throw Directory.Failure.unavailable }, readMain: { .value(main) })
        let inputs = Directory.Inputs(computer: main, name: "Desk", creation: .available)
        let names = ["Writer", "Ginger", "Study", "Casa", "Research", "旅", "Piano", "Bree"]
        var records = names.enumerated().map { index, name in
            Registry.newRecord(name: index == 1 ? "default" : "a\(index)", displayName: name,
                               generation: String(format: "00000000-0000-4000-8000-%012d", index))
        }
        records[1].inbox.current = Registry.digest(.inbox, "owner@example.test")
        let legacy = Registry.Document(version: 1, records: records)
        try Registry.write(legacy, paths)
        let bytes = try Data(contentsOf: paths.registry)
        let preview = try dir.status()
        check("D19 read-only legacy projection leaves its bytes intact", (try? Data(contentsOf: paths.registry)) == bytes)
        let full = try dir.build(inputs)
        check("D20 all eight characters, main first, independent of old names",
              full.entries.map(\.character) == AssistantCharacter.allCases && full.entries.first?.name == "Ginger"
                && full.reason == .full && !full.canCreate && preview == (try? dir.status())
                && (try? Registry.read(paths))?.record("default")?.inbox == records[1].inbox
                && (try? ComputerDirectory(json: full.json)) == full)
        var bad = inputs
        bad.observations = [.init(identity: full.entries[0].identity, state: .working),
                            .init(identity: full.entries[0].identity, state: .free)]
        check("D21 duplicate observations and malformed machine names are refused",
              (try? dir.build(bad)) == nil && (try? dir.build(.init(computer: main, name: "Desk\n1", creation: .available))) == nil)
        let wrong = try AssistantIdentity(id: "a0", generation: records[0].generation, key: main)
        bad.observations = [.init(identity: wrong, state: .unknown)]
        check("D22 an extra cannot use the main key", (try? dir.build(bad)) == nil)
        try Registry.write(legacy, paths)
        var hooks = ProfileLifecycle.Hooks()
        hooks.paths = paths
        hooks.leaseDirectory = { _, _ in paths.root.appendingPathComponent("leases/a0") }
        hooks.configRoot = { _ in paths.root.appendingPathComponent("config-a0") }
        hooks.dataRoot = { _ in paths.root.appendingPathComponent("data-a0") }
        hooks.disableUnit = { _ in }
        hooks.removePreferences = { _ in }
        hooks.homeFolder = { _ in nil }
        hooks.barrierActive = { false }
        hooks.shareLock = { nil }
        try ProfileLifecycle.remove(name: "a0", confirmedGeneration: records[0].generation, hooks: hooks)
        let survivors = try dir.build(inputs)
        check("D22a removing before migration preserves every surviving character",
              survivors.canCreate && survivors.entries == full.entries.filter { $0.identity.id != "a0" })
        var stored = ""
        try AssistantName.set("Équipe", mode: .assistant, profile: "a2", paths: paths, save: { stored = $0 })
        let changed = try dir.build(inputs)
        check("D22b an extra can take a custom name without changing identity or character",
              stored == "Équipe" && changed.entries[1].name == stored && changed.revision > survivors.revision
                && changed.entries[1].identity == survivors.entries[1].identity
                && changed.entries[1].character == survivors.entries[1].character)
        for i in 0..<7 {
            var corrupt = legacy
            switch i {
            case 0: corrupt.records.remove(at: 1)
            case 1: corrupt.records[2].displayName = "WRITER"
            case 2: corrupt.records[2].generation = records[0].generation
            case 3: corrupt.records[0].character = "invalid"
            case 4: corrupt.records[0].state = "adding"
            case 5: corrupt.records.append(records[0])
            default: corrupt.records[0].displayName = "confirm"
            }
            try Registry.write(corrupt, paths)
            let original = try Data(contentsOf: paths.registry)
            check("D23 invalid registration \(i) is never healed by projection",
                  (try? dir.build(inputs)) == nil && (try? Data(contentsOf: paths.registry)) == original)
        }
        try Data("{".utf8).write(to: paths.registry)
        check("D24 corrupt registry never means solo", (try? dir.prepare()) == nil)
        try FileManager.default.removeItem(at: paths.registry)
        let missing = Directory(paths: paths, readName: { "Ginger" }, readMain: { .value(main) })
        check("D25 a vanished registry cannot revive the solo directory", (try? missing.prepare()) == nil)

        let isolated = Registry.Paths(root: scratch("independent"))
        let second = Directory(paths: isolated, readName: { "Ginger" }, readMain: { .value(other) })
        let secondRoster = try second.prepare()
        check("D26 assignment and generation belong to one installation",
              secondRoster.members.first?.character == .bree && secondRoster.members.first?.generation != preview.members[0].generation
                && (try? second.build(inputs)) == nil)
        try Data("bad".utf8).write(to: isolated.firstAssistant)
        check("D27 a damaged solo identity is never replaced",
              (try? second.prepare()) == nil && (try? Data(contentsOf: isolated.firstAssistant)) == Data("bad".utf8))

        let race = Registry.Paths(root: scratch("character-race"))
        try Registry.write(.init(version: 1, records: Array(records.prefix(3))), race)
        let local = Directory(paths: race)
        let basis = try local.prepare()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            let row = basis.members[i + 1]
            _ = try? MachineDirectory(paths: race).edit(row, revision: basis.revision, character: .verdi)
        }
        let after = try local.status()
        check("D28 concurrent assignments have exactly one winner",
              after.members.filter { $0.character == .verdi }.count == 1 && after.revision == basis.revision + 1
                && Set(after.members.map(\.character)).count == 3)
    }
}
