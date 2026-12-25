import Foundation

/// `profiles add`, `stop`, `rename` and `start` as a user types them, with
/// the first assistant off and, on Linux, without user services.
extension ProfileHarness {
    func commandsSection() {
        do {
            let lab = try ProfileHarness(only: nil)
            let stop = lab.root.appendingPathComponent("runner-stop")
            defer {
                try? Data().write(to: stop)
                _ = until(40) { !AssistantControl.supervisorRunning(lab.regPaths) }
                lab.reapLeasedProcesses()
                lab.purgeProfileDomains()
                lab.cleanup()
            }
            try lab.writeDefaultSecrets(["llm_provider": "openai_compatible", "openai_compatible_base_url": "http://127.0.0.1:9/v1",
                                         "openai_compatible_model": "mock-model", "openai_compatible_api_key": "k",
                                         "assistant_name": "Bree", "user_name": "Test"])
            commandChecks(lab, stop: stop)
        } catch { check("commands fixture", false, "\(error)") }
    }

    private func commandChecks(_ lab: ProfileHarness, stop: URL) {
        func profiles(_ args: String...) -> Run {
            lab.run(["profiles"] + args,
                    extraEnv: ["BRIGLIA_TEST_SUPERVISOR_STOP_FILE": stop.path, "BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP": "1",
                               "BRIGLIA_RUNTIME_STARTUP_PACKS": "0", "BRIGLIA_RUNTIME_STARTUP_PYTHON": "0"],
                    removeEnv: ["BRIGLIA_TEST_ADD_ONLY", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"])
        }
        func running() -> Int { lab.liveAssistants(lab.extraLeaseDir("cmd")).count }
        var record: AssistantRegistry.Record? { lab.registryDoc()?.record("cmd") }

        let added = profiles("add", "cmd", "--name", "Cmd", "--home", lab.root.appendingPathComponent("home-cmd").path, "--copy-keys")
        check("commands: an added assistant starts at once and the command says so, also while the first one is off",
              added.status == 0 && (added.out.contains("Starting…") || added.out.contains("Avvio in corso…"))
                && until(60) { running() == 1 } && lab.liveAssistants(lab.defaultMembers).isEmpty, added.out)

        let stopped = profiles("stop", "cmd")
        Thread.sleep(forTimeInterval: 2)
        check("commands: stop keeps it off", stopped.status == 0 && running() == 0 && record?.autostart == false, stopped.out)

        let renamed = profiles("rename", "cmd", "--name", "Office", "--character", "domino")
        let name = record?.displayName, character = record?.character
        let again = profiles("rename", "cmd", "--character", "hugo")
        check("commands: rename changes the name and the character, or one of them",
              renamed.status == 0 && name == "Office" && character == "domino"
                && again.status == 0 && record?.displayName == "Office" && record?.character == "hugo", renamed.out + again.out)

        let before = lab.registryDoc()
        let wrong = [profiles("rename", "cmd"), profiles("rename", "nobody", "--name", "X"), profiles("start", "nobody"), profiles("start", "default"),
                     profiles("stop", "default")]
        check("commands: nothing to change, an unknown assistant and starting or stopping the first one are refused",
              wrong.allSatisfy { $0.status != 0 } && lab.registryDoc() == before && running() == 0, wrong.map(\.out).joined())

        let started = profiles("start", "cmd")
        check("commands: start turns it on again", started.status == 0 && until(60) { running() == 1 } && record?.autostart == true, started.out)
    }
}
