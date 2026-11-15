import BrigliaLink
import Foundation

/// A paired phone's state, made without a relay: for the lifecycle fixture
/// of stage S5a (`scripts/chat_lifecycle_baseline.py` runs the candidate a
/// third time with the experimental switch on and this state in place, and
/// requires the same request bytes as without it).
@MainActor
enum PhoneChannelSeed {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Leaves in the secret store and the data root what a paired
    /// assistant has: its key, one relay address (a loopback port nobody
    /// listens on), and the link's files with one phone paired through the
    /// link's own pairing, answered by a pairing request made by hand.
    /// The next `ConversationManager` of this process starts its phone
    /// link at launch, over loopback endpoints.
    static func pairedState() throws {
        var entropy = SystemEntropy()
        let assistant = LinkSecretKey.generate(entropy: &entropy)
        let device = LinkSecretKey.generate(entropy: &entropy)
        try KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: LinkHex.encode(assistant.secretBytes()))
        try PrivateStorage.ensureDirectory(StoragePaths.dataRoot)
        let disk = PhoneLinkDisk(directory: StoragePaths.dataRoot)
        try disk.saveRelays(["ws://127.0.0.1:1"])
        var link = AssistantLink(assistant: assistant.publicKey, storage: PhoneLinkStorage(disk: disk))
        let now = LinkTime(milliseconds: Int64(Date().timeIntervalSince1970 * 1000))
        _ = link.beginRecovery()
        _ = link.finishRecovery([], now: now, entropy: &entropy)
        let secret = try link.startPairing(now: now, entropy: &entropy)
        let request = try ControlMessage(.pairRequest, [
            .init("secret", .string(LinkBase64URL.encode(secret))), .init("name", .string("Fixture phone")),
            .init("app", .string("fixture")), .init("platform", .string("sim")),
        ])
        let rumor = try LinkEnvelope(body: .control(request), sentAt: now).rumor(from: device.publicKey, to: assistant.publicKey)
        let wrap = try GiftWrap.wrap(
            rumor, author: device, recipient: assistant.publicKey, delivery: .durable, now: now.seconds, entropy: &entropy)
        var intake = LinkIntake()
        let gate = link
        guard case .opened(let opened) = intake.take(wrap, recipient: assistant, now: now, admits: { gate.admitsSigner($0, now: now) }) else {
            throw Failure(description: "the pairing request was not opened")
        }
        _ = link.receive(opened, now: now, entropy: &entropy)
        guard link.devices.count == 1, disk.failedSaves == 0 else { throw Failure(description: "the phone was not paired") }
        ConversationManager.phoneLinkConfigurationForTesting = ChannelWorld.configuration()
    }

    /// What a manager's phone link is, for the fixture's evidence file.
    static func report(_ manager: ConversationManager) -> [String: Any] {
        let snapshot = manager.phoneLink?.snapshot()
        return [
            "switch": PhoneExperiment.isEnabled(), "link": manager.phoneLink != nil, "channel": manager.channels[.phone] != nil,
            "devices": snapshot?.devices.count ?? 0, "ready": snapshot.map { $0.pause == nil && $0.started } ?? false,
            "dialled": (snapshot?.setsMade ?? 0) >= 1,
        ]
    }
}
