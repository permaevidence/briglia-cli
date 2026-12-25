import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The live hub: `briglia menu` while Briglia is running. The running agent
/// serves the same page (menu.html) itself, like the browser settings host:
/// no second process, no lease hand-off. Every save goes through the agent's
/// single settings writer (plan Part B): applied now, or staged until the
/// agent is idle when it changes a route; the agent reloads its settings
/// itself. Stop ends the running Briglia after the page received its answer.
@MainActor
final class MenuHost {
    private static var shared: MenuHost?
    let auth: PageAuthorizer
    let menu: MenuWorkflow
    let server: QuickSetupHTTPServer
    private var watcher: Task<Void, Never>?
    private var stopping = false
    private(set) var stopped = false

    /// Answer of a save refused because Briglia is busy (a turn, subagent,
    /// watcher or memory work in flight). `MenuWorkflow.applyError` shows it
    /// in the page language.
    static let busyAnswer: [String: Any] = ["ok": false, "error": ["code": "agent_busy",
        "message": "Briglia is busy with a message right now. Try again when it has answered."] as [String: Any]]

    /// The page's Stop under a host, decided when it is pressed: `stopping`
    /// once the stop is recorded (the durable intent, a new generation per
    /// press, also over a hand-over accepted before) or a stop was already
    /// accepted; otherwise it was not recorded, and nothing is closed by
    /// this press. Every press that is told `stopping` is owed its page's
    /// answer: the teardown does not close the page's server until
    /// `delivered` says the page has it (bounded).
    static func hostedStopDecision(_ manager: ConversationManager,
                                   delivered: @escaping @MainActor @Sendable () async -> Void = { await MenuHost.stopAnswerDelivered() })
        -> @MainActor @Sendable () -> MenuLive.HostedStop {
        { [weak manager] in
            guard let manager else { return .notSaved }
            switch HostQuit.shared.stopPill(on: .live(manager)) {
            case .notRecorded: return .notSaved
            case .closing: return .closing
            case .alreadyStopping:
                // The stop is another request's; this page's answer is
                // owed all the same.
                let token = HostQuit.shared.beginDelivery()
                Task { @MainActor in
                    await delivered()
                    HostQuit.shared.endDelivery(token)
                }
                return .stopping
            case .recorded:
                HostQuit.shared.carryOut(manager: manager, delivery: delivered)
                return .stopping
            }
        }
    }

    /// Under a host: the hub's page has its answer to Stop and the hub is
    /// closed (set by the hub's watcher, through `hostedShutdown`).
    nonisolated(unsafe) static var stopAnswerOut = false

    /// Returns when the page has its answer to Stop, or after the delivery
    /// limit.
    static func stopAnswerDelivered() async {
        let limit = ProcessInfo.processInfo.systemUptime + HostQuit.deliveryLimitSeconds
        while !stopAnswerOut, ProcessInfo.processInfo.systemUptime < limit {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Under a host: called once the page has its answer to a Stop it had
    /// decided (set with the hub).
    nonisolated(unsafe) static var hostedShutdown: (@MainActor () -> Void)?

    private init(manager: ConversationManager) async throws {
        Self.stopAnswerOut = false
        Self.hostedShutdown = { Self.stopAnswerOut = true }
        guard let directory = QuickSetupPreflight.pageDirectory(),
              ["menu.html", "menu.js", "menu.css"].allSatisfy({ FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) else {
            throw BrowserSettingsWorkflow.Invalid(text: "The menu page is missing from this installation. Reinstall Briglia.")
        }
        var env = MenuEnvironment()
        let runner = SetupJobRunner(secrets: [:])
        auth = try PageAuthorizer(runner: runner)
        let mode = Self.runMode()
        env.live = MenuLive(mode: mode, stop: { MenuHost.stopRunningBriglia(mode: mode) })
        if HostContext.isHosted {
            // Stop under a host: the intent is written in the page's own
            // action (a new generation per press); a quit already accepted
            // on the socket is the same outcome.
            env.live?.hostedStop = Self.hostedStopDecision(manager)
        }
        Self.wireLive(&env, manager: manager)
        menu = MenuWorkflow(env: env, runner: runner)
        let box = QuickSetupSession.PortBox()
        let router = QuickSetupRouter(workflow: auth, pageDirectory: directory) { box.port }
        router.menu = menu
        server = QuickSetupHTTPServer { await router.handle($0) }
        // What the page saves, it is told: the answer to each of its
        // actions is owed until it is written (an accepted quit's teardown
        // revokes the page and closes this server only after that).
        server.owedAnswer = HostQuit.pageAnswers
        try server.start()
        box.port = server.port
        await menu.start()
    }

    /// The live seams (KEYLESS_WEB_AND_LIVE_MENU plan Part B): the menu's
    /// default writes are prepared in this process and committed by the
    /// agent's own settings writer (`SettingsClient.inProcessOwner`) —
    /// a key replacement applies at once, even mid-task; a change of what
    /// the model, its tools or the media and email paths use waits for an
    /// idle point (staged, shown as waiting). No save waits for an idle agent.
    static func wireLive(_ env: inout MenuEnvironment, manager: ConversationManager, origin: String = "menu") {
        // Every commit goes to THIS agent's writer.
        let commit: MenuSettings.Commit = { [weak manager] change, stillValid in
            guard let manager else { return .refused("Briglia has stopped; nothing was saved.") }
            return await manager.settingsWriter.commit(change, stillValid: stillValid)
        }
        env.apply = { await MenuSettings.apply($0, checkpoint: $1, commit: commit, origin: origin) }
        env.subscription = { await MenuSettings.subscription($0, checkpoint: $1, commit: commit, origin: origin) }
        env.publishLogin = { try await MenuSettings.publishLogin($0, checkpoint: $1, commit: commit) }
        env.markComplete = { await MenuSettings.markComplete(commit: commit) }
        // Assistants page (§28.3): every action is refused while a wipe or a
        // Mind import holds the restore gate.
        env.assistants.restoreGateUp = { [weak manager] in manager?.isRestoringMind ?? false }
        env.assistants.admit = { [weak manager] in await manager?.admitAssistantsMenuOperation() ?? false }
        env.assistants.release = { [weak manager] in await manager?.endAssistantsMenuOperation() }
        env.switchAdmit = { [weak manager] in await manager?.beginSwitchSensitive() ?? false }
        env.switchRelease = { [weak manager] in await manager?.endSwitchSensitive() }
        // Phone app card (experimental, stage S6): the running assistant
        // owns the phone link; the page asks it directly.
        env.phone.remote = { [weak manager] request in
            manager?.phoneRemote(request) ?? ["ok": false, "message": "Briglia has stopped."]
        }
        // The switch state, on or off (PHONE_MENU_DEFAULT_ON_PLAN §3.3): not
        // through the gated `phoneRemote`.
        env.phone.switchState = { [weak manager] in
            manager?.phoneSwitchState() ?? PhoneAppSwitch.state()
        }
        env.loginBlock = { [weak manager] in
            if manager?.subscriptionLoginInProgress == true { return .telegramLogin }
            return (try? SubscriptionSetup.checkLoginReplacement()) == nil ? .activeLogin : nil
        }
    }

    /// A link to the live menu, opening it when it isn't open (a second
    /// `briglia menu` gets a fresh link; the old one stops working).
    static func open(manager: ConversationManager) async throws -> String {
        if let host = shared, !host.stopped, !host.stopping {
            _ = await host.auth.rotate()
            return await host.link()
        }
        let host = try await MenuHost(manager: manager)
        shared = host
        host.watch()
        return await host.link()
    }

    private func link() async -> String {
        "http://127.0.0.1:\(server.port)/start?t=\(await auth.launchToken)"
    }

    /// Closes the page when it said goodbye (Close or Stop) or after 30
    /// idle minutes; Stop then ends Briglia.
    private func watch() {
        watcher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self else { return }
                if self.menu.closing != nil {
                    _ = await self.server.waitForCompletionDelivery()
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    let stopBriglia = self.menu.stopRequested
                    await self.stop()
                    if stopBriglia { self.menu.env.live?.stop() }
                    return
                }
                if Date().timeIntervalSince(self.server.lastActivity) > 1800, self.menu.busy == nil {
                    await self.stop()
                    return
                }
            }
        }
    }

    func stop() async {
        if stopped { return }
        if stopping {
            while !stopped { try? await Task.sleep(nanoseconds: 50_000_000) }
            return
        }
        stopping = true
        server.stop()
        _ = await auth.rotate()
        await menu.shutdown()
        while await auth.inFlightOperations > 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
        watcher?.cancel(); watcher = nil
        stopped = true
        if Self.shared === self { Self.shared = nil }
    }

    static func stopShared() async { await shared?.stop() }

    /// "service" when this Briglia is the Linux background service (systemd
    /// sets INVOCATION_ID for its units), else "terminal".
    nonisolated static func runMode(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        // Started by the Briglia app (host contract): the page's words
        // name the app, not a Terminal window.
        if HostContext.isHosted { return "app" }
        #if os(Linux)
        return environment["INVOCATION_ID"].map { !$0.isEmpty } == true ? "service" : "terminal"
        #else
        return "terminal"
        #endif
    }

    /// Stop from the live hub. The service is stopped and taken off boot
    /// (systemd ends this process); a terminal Briglia shuts down gracefully
    /// through its own SIGTERM path.
    nonisolated static func stopRunningBriglia(mode: String) {
        // Under a host (host contract): the page's action already recorded
        // the stop; this only carries the accepted shutdown out, with its
        // exit record.
        if HostContext.isHosted, let shutdown = hostedShutdown {
            Task { @MainActor in shutdown() }
            return
        }
        #if os(Linux)
        if mode == "service" {
            Thread.detachNewThread {
                // This systemctl is part of the service that it stops: waiting
                // for the end, it would keep the service from ending.
                _ = AgentServiceSupport.run("systemctl", ["--user", "disable", "--now", "--no-block", AgentServiceSupport.ownUnitName])
            }
            return
        }
        #endif
        kill(getpid(), SIGTERM)
    }
}
