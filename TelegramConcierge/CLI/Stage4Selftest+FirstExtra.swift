import Foundation

/// The first extra on an ordinary daemon that was started without any switch:
/// once from the live menu page, once with `/newassistant` on Telegram. Each
/// runs in its own never-multi scratch installation.
extension Stage4Harness {
    static let firstExtraRoutes = ["first-extra-menu", "first-extra-telegram"]

    private func ordinaryDaemon() async -> (ConversationManager, InstanceLease)? {
        unsetenv(AssistantProfile.experimentalKey)
        guard !CoordinationMode.active, SoloPublication.enter(),
              case .success(let owner) = InstanceLease.acquire(label: "daemon") else { return nil }
        let manager = await freshManager()
        manager.isPolling = true
        manager.runMode = .full
        manager.startUpgradeMonitor()
        manager.activateUpgradeWorker(owner, kind: "daemon")
        _ = try? MachineDirectory().prepare()
        check("FE1 the daemon starts as the only assistant: no registry, no lease, no update monitor",
              !CoordinationMode.active && MemberEntry.current == nil && manager.upgradeMonitorTask == nil
              && !UpgradeWork.shared.participating && owner.verifiesOwner())
        return (manager, owner)
    }

    private func stop(_ manager: ConversationManager, _ owner: InstanceLease) {
        manager.isPolling = false
        manager.sealUpgradeWork(exiting: false)
        MemberEntry.current?.release()
        owner.release()
    }

    private func checkJoined(_ manager: ConversationManager, _ owner: InstanceLease, _ profile: String) {
        check("FE3 it is active, and the running first assistant joined it without a restart",
              registry()?.records.map(\.name) == [AssistantProfile.defaultName, profile]
              && registry()?.record(profile)?.state == "active" && CoordinationMode.active
              && MemberEntry.current?.verifiesCurrentProcess() == true && owner.verifiesOwner()
              && manager.upgradeMonitorTask?.isCancelled == false && !manager.admissionPaused
              && UnleasedInstances.findings().isEmpty)
    }

    func firstExtraMenuSection() async {
        guard let (manager, owner) = await ordinaryDaemon() else { check("FE0 fixture", false); return }
        defer { stop(manager, owner) }
        var env = MenuEnvironment()
        env.snapshot = { MenuSnapshot() }
        env.toolchainStatus = { ToolchainService.DesktopStatus(doctorRan: true, missing: [], libreOffice: true, mandatoryMissing: []) }
        env.security = { [:] }
        env.assistants.readDetails = { _ in (nil, nil) }
        env.live = MenuLive(mode: "terminal", stop: {})   // The page of the running first assistant.
        MenuHost.wireLive(&env, manager: manager)
        let menu = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
        await menu.start()
        let block = menu.status()["assistants"] as? [String: Any]
        check("FE2 the page offers another assistant, with the free characters",
              (block?["cards"] as? [Any])?.isEmpty == true
              && (block?["free_characters"] as? [String])?.contains("ginger") == true, "\(String(describing: block))")
        startedProfiles = []
        let add = await menu.handle(["action": "assistant_add", "name": "Work", "character": "ginger"])
        check("FE2a Add works, and turns it on", add?["ok"] as? Bool == true && startedProfiles == ["work"]
              && registry()?.record("work")?.autostart == true, "\(String(describing: add?["message"]))")
        checkJoined(manager, owner, "work")
        check("FE4 it has the chosen character", registry()?.record("work")?.character == "ginger")

        // Delete it again from its card.
        let home = AssistantProfile.readMetadata("work")?.homeFolder ?? ""
        let file = URL(fileURLWithPath: home).appendingPathComponent("mine.txt")
        try? Data("mine".utf8).write(to: file)
        startedProfiles = []
        AssistantControl.stopOverride = { _ in throw AssistantControl.ControlError("still busy") }
        let refused = await menu.handle(["action": "assistant_delete", "profile": "work", "name": "Work"])
        check("FE5 if it can't be stopped nothing is deleted and it is started again",
              refused?["ok"] as? Bool == false && registry()?.record("work")?.state == "active"
              && registry()?.record("work")?.autostart == true && startedProfiles == ["work"]
              && FileManager.default.fileExists(atPath: AssistantProfile.extraConfigRoot("work").path))
        AssistantControl.stopOverride = { _ in "stopped" }
        let main = registry()?.record(AssistantProfile.defaultName)
        let deleted = await menu.handle(["action": "assistant_delete", "profile": "work", "name": "Work"])
        check("FE6 Delete removes its private folders and keeps the user's files and the first assistant",
              deleted?["ok"] as? Bool == true && registry()?.record("work") == nil && registry()?.records.map(\.generation) == main.map { [$0.generation] }
              && !FileManager.default.fileExists(atPath: AssistantProfile.extraConfigRoot("work").path)
              && !FileManager.default.fileExists(atPath: AssistantProfile.extraDataRoot("work").path)
              && (try? Data(contentsOf: file)) == Data("mine".utf8) && owner.verifiesOwner() && !manager.admissionPaused,
              "\(String(describing: deleted?["message"]))")
        await menu.shutdown()
    }

    func firstExtraTelegramSection() async {
        guard let (manager, owner) = await ordinaryDaemon() else { check("FE0 fixture", false); return }
        defer { stop(manager, owner) }
        let hold = AsyncGate()
        ConversationManager.managedBotCreationHookForTesting = { await hold.wait() }
        defer { ConversationManager.managedBotCreationHookForTesting = nil }
        api.clear()
        await manager._testProcessUpdate(Self.update(1, ["text": "/newassistant Health\ncharacter: ginger"]))
        let pending = ManagedBots.loadPending()
        check("FE2 the invitation names the character and says to give each assistant its own area",
              pending?.phase == .waiting && pending?.character == "ginger"
              && api.texts().contains { $0.contains(ManagedBots.workAreaNote) })
        api.tokens[9301] = S4FakeBotAPI.token(9301)
        startedProfiles = []
        await manager._testProcessUpdate(Self.created(2, bot: 9301, username: pending?.suggestedUsername ?? ""))
        let wipe = await manager.multiAssistantBusyRefusal(outcome: (" x", " x"))
        check("FE2a a wipe or memory import waits while the first extra is being created, before any registry exists",
              wipe?.contains("new assistant") == true && !AssistantRegistry.exists(), "\(String(describing: wipe))")
        hold.open()
        await waitCreation(manager)
        checkJoined(manager, owner, "health")
        check("FE4 it has the chosen character and its own bot, and was started",
              registry()?.record("health")?.character == "ginger" && startedProfiles == ["health"]
              && registry()?.record("health")?.bot.current == AssistantRegistry.digest(.bot, S4FakeBotAPI.token(9301))
              && ManagedBots.loadPending() == nil)
    }
}
