import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. Bootstrap has already selected the lab's extra profile.
@MainActor
enum HostContractWorkChoice {
    private static func lab(_ log: HostCheckLog) -> [String]? {
        guard adaCLIVersion.hasSuffix("-dev"), HostContractRoutePicker.checkRoots(log),
              let home = ProcessInfo.processInfo.environment["HOME"], home.count > "/tmp/bhc-".count,
              !home.dropFirst("/tmp/bhc-".count).contains("/"),
              AssistantProfile.experimentalEnabled, AssistantProfile.selectedName == "work" else { return nil }
        let c = home + "/c", d = home + "/d"
        let config = c + "/briglia-profiles/work", data = d + "/briglia-profiles/work"
        let main = [c + "/briglia", d + "/briglia"]
        let shared = [c + "/briglia-shared", d + "/briglia-shared"]
        var info = stat()
        for path in [home, c, d, c + "/briglia-profiles", d + "/briglia-profiles", config, data] + main {
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        }
        for path in shared {
            guard lstat(path, &info) == 0 ? info.st_mode & S_IFMT == S_IFDIR : errno == ENOENT else { return nil }
        }
        let fm = FileManager.default
        guard StoragePaths.configRoot.path == config, StoragePaths.dataRoot.path == data,
              AssistantProfile.selectedConfigRoot().path == config, AssistantProfile.selectedDataRoot().path == data,
              AssistantProfile.selectedMetadata?.name == "work",
              KeychainHelper.secretStorePath == config + "/secrets.json",
              SettingsPendingStore.url.path == config + "/settings-pending.json",
              ReplacementEpoch.url.path == data + "/replacement-epoch",
              ProviderAccounts.mainRoot.path == main[0], MachinePaths.defaultDataRoot().path == main[1],
              MachinePaths.sharedRoot().path == shared[1],
              (try? fm.contentsOfDirectory(atPath: config)) == ["profile.json"],
              (try? fm.contentsOfDirectory(atPath: data)) == [],
              let files = try? fm.contentsOfDirectory(atPath: main[0]),
              !Set(files).subtracting(["secrets.json", "secrets.lock"]).isEmpty,
              (try? fm.contentsOfDirectory(atPath: main[1]))?.isEmpty == false else { return nil }
        return main + shared
    }

    private static func fingerprint(_ roots: [String]) -> [String] {
        roots.filter { FileManager.default.fileExists(atPath: $0) } + HostContractLab.treeFingerprint(roots)
    }

    static func run(_ log: HostCheckLog) async {
        let roots = lab(log)
        log.check("WC01 isolated dev lab with fresh selected Work roots and main sentinels", roots != nil)
        guard let roots else { return }
        // Extra writers open the main sidecar with O_CREAT. Both files must
        // already exist so even the first Work write leaves main unchanged.
        let main = ProviderAccounts.mainRoot
        let lock = main.appendingPathComponent("secrets.lock")
        let raw = try? ProviderAccounts.read(main)
        // An unmigrated main store consults the executable's preferences.
        let empty = raw == [:] && ProcessInfo.processInfo.processName != "briglia"
        let ready = (empty || raw == [ProviderAccounts.backendMigrated: "1"]) && HostFiles.read(lock).value == Data()
        log.check("WC02 empty main settings and lock already provisioned", ready)
        guard ready, let raw else { return }
        let before = fingerprint(roots)
        var failure: String?
        do {
            let computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
            let work = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
            let device = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
            let target = try AssistantIdentity(id: "work", generation: "work-one", key: work)
            let scope = PickerService.Scope(computer: computer, target: target)
            let authority = UpgradeAuthority.phone(device: device.hex, pairing: "fixture-pair", generation: 1, link: work.hex, wipe: 0)
            let context = PhoneRequestContext(device: device, requestID: "fixture-request", pairingGeneration: 1,
                                              wipeGeneration: 0, validity: PhoneRequestValidity())
            let phone = try PickerService.Access.phone(scope: scope, authority: authority, context: context)
            let model = HostContractPickerV2.other
            let service = PickerService(current: { scope }, authorized: { $0 == scope && $1 == authority },
                fetch: { id, key in
                    guard id == model, key == "fixture-router" else { return nil }
                    return HostContractPickerV2.endpoints(["lab"])
                }, pairingValid: { $0 == authority })
            let owner = FakeSettingsOwner()
            let writer = SettingsWriter(host: owner)
            writer.pickerService = service
            guard writer.legacyPhoneFixture else { throw PickerService.Refusal(.revoked) }
            let accounts = try ProviderAccounts.mainSettings(raw)
            let fixture = [
                ProviderProfiles.openaiApiKeyKey: "fixture-api", ProviderProfiles.openaiModelKey: HostContractPickerV2.api,
                ProviderProfiles.openaiEffortKey: "low", KeychainHelper.openRouterApiKeyKey: "fixture-router",
                KeychainHelper.openRouterModelKey: HostContractPickerV2.original, KeychainHelper.openRouterReasoningEffortKey: "medium"
            ]
            try KeychainHelper.initializeExtra(ProviderAccounts.compact(fixture, main: accounts), basis: SettingsDigest.ofStore(accounts))
            try ProviderProfiles.activate(.openai)
            let original = try KeychainHelper.strictSnapshot()
            let writes = KeychainHelper._testWriteCount
            owner.busy = true
            let initial = try service.snapshot(phone)
            let query = try PickerHostQuery(context: initial.context, model: model)
            let listing = await service.hosts(query, access: phone)
            let choice = try PickerSelection(provider: "openrouter", model: model, effort: .xhigh, host: .company("lab"))
            let op = try AssistantOperation(operationID: "work-ai", computer: computer, target: target, revision: nil,
                                           action: .pick(.init(basis: initial.context.basis, selection: choice)))
            let api = initial.providers.first { $0.id == "openai" }
            log.check("WC03 Work offers the proposed model, effort and host while OpenAI is active",
                      initial.active == "openai" && api?.model == HostContractPickerV2.api && api?.effort == .low
                      && initial.change == nil && listing?.query == query
                      && listing?.rows.map(\.slug) == ["lab"] && op.matches(initial, listing: listing))
            let result = try await writer.applyPicker(op, access: phone)
            guard let staged = try SettingsPendingStore.read().slots["ai"]?.staged else {
                throw PickerService.Refusal(result.code)
            }
            log.check("WC04 busy Work stages the phone operation without switching",
                      result.code == .pending && result.matches(op) && staged.change.pickerIntent?.operation == op
                      && staged.change.pickerIntent?.authority == authority && owner.reconciles.isEmpty
                      && (try? KeychainHelper.strictSnapshot()) == original)

            func binding(_ identity: AssistantIdentity) -> HostPickerRead.Binding {
                .init(installationID: "fixture-install", callerID: "fixture-mac",
                      scope: .init(computer: computer, target: identity))
            }
            func reader(for identity: AssistantIdentity) -> HostPickerRead {
                let grant = HostPickerRead.Grant(binding: binding(identity), features: ["computer_v1", "picker_v2"])
                return HostPickerRead(currentGrant: { grant })
            }
            let mac = reader(for: target)
            @MainActor func macSnapshot() throws -> PickerSnapshot {
                let bytes = try mac.read(binding(target)).get()
                let snapshot = try PickerSnapshot(json: LinkJSON.parse(bytes: Array(bytes), maximumBytes: 20_000))
                let text = String(decoding: bytes, as: UTF8.self)
                let forbidden = ["fixture-", device.hex, staged.ticket, staged.change.id, "://", "/tmp/", "api_key"]
                guard snapshot.context.computer == computer, snapshot.context.target == target,
                      bytes == Data(snapshot.json.encoded().utf8), !forbidden.contains(where: { text.contains($0) }) else {
                    throw HostPickerRead.Failure.unavailable
                }
                return snapshot
            }
            let pending = try macSnapshot()
            log.check("WC05 Mac sees the original Work route and complete pending choice",
                      pending.context == initial.context && pending.active == "openai" && pending.providers == initial.providers
                      && pending.change?.status == .pending && pending.change?.operationID == op.operationID
                      && pending.change?.selection == choice)
            let first = try AssistantIdentity(id: "default", generation: "main-one", key: computer)
            log.check("WC06 main cannot read Work even with a matching main grant",
                      mac.read(binding(first)) == .failure(.denied) && reader(for: first).read(binding(first)) == .failure(.denied))
            let retry = try await writer.applyPicker(op, access: phone)
            let waiting = try SettingsPendingStore.read()
            log.check("WC07 retry keeps one ticket and the original settings",
                      retry == result && waiting.slots["ai"]?.staged?.ticket == staged.ticket
                      && waiting.callerRequests?.count == 1 && waiting.stagedCategories == ["ai"] && owner.reconciles.isEmpty
                      && KeychainHelper._testWriteCount == writes && (try? KeychainHelper.strictSnapshot()) == original)

            owner.busy = false
            let applied = await writer.applyStaged(category: "ai")
            let saved = try KeychainHelper.strictSnapshot()
            log.check("WC08 idle settlement commits the complete Work route",
                      applied?.state == .applied && saved[ProviderProfiles.activeProfileKey] == "openrouter"
                      && saved[KeychainHelper.openRouterModelKey] == model && saved[KeychainHelper.openRouterReasoningEffortKey] == "xhigh"
                      && OpenRouterPinMap.effectivePin(saved, model: model) == ["lab"] && owner.reconciles.count == 1)
            let replay = try await writer.applyPicker(op, access: phone)
            let journal = try SettingsPendingStore.read()
            let outcomes = journal.lastResults
            log.check("WC09 replay leaves one reconciliation and no pending work",
                      replay.code == .applied && replay.matches(op) && owner.reconciles.count == 1
                      && owner.reconciles.first?.routeChanged == true && journal.callerRequests?.count == 1
                      && journal.slots.values.allSatisfy(\.isEmpty) && journal.attempts.isEmpty
                      && outcomes.count == 1 && outcomes.first?.state == "applied" && outcomes.first?.ticket == staged.ticket
                      && KeychainHelper._testWriteCount == writes + 1 && (try? KeychainHelper.strictSnapshot()) == saved)
            let settled = try macSnapshot()
            let router = settled.providers.first { $0.id == "openrouter" }
            log.check("WC10 Mac and phone agree on the applied Work choice",
                      settled == (try? service.snapshot(phone)) && settled.context.basis != initial.context.basis
                      && settled.change?.status == .applied && settled.change?.operationID == op.operationID
                      && settled.change?.selection == choice && settled.active == "openrouter"
                      && router?.model == model && router?.effort == .xhigh
                      && router?.models.first(where: { $0.id == model })?.host == .company("lab"))
        } catch let refusal as PickerService.Refusal {
            failure = refusal.code.rawValue
        } catch { failure = String(describing: type(of: error)) }
        log.check("WC11 Work choice completed with main and shared trees unchanged",
                  fingerprint(roots) == before && failure == nil, failure ?? "")
    }
}
