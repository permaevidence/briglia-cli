/// BrigliaLink: the phone link's crypto and wire protocol, shared by the
/// CLI and the iOS app. It computes and nothing else: no files, no sockets,
/// no clock, no logging (scripts/briglia_link_boundary.py enforces that on
/// the source). The host supplies bytes, the time and the transport.
///
/// Stage S2 (this content): keys and BIP-340 (`LinkSecretKey`,
/// `LinkPublicKey`), NIP-44 version 2 (`NIP44`, with its own `ChaCha20`),
/// NIP-01 events (`NostrEvent`, `NostrRumor`, `LinkJSON`), NIP-59 gift wrap
/// (`GiftWrap`), NIP-17 rumors (`DirectMessage`), NIP-42 and NIP-09
/// (`RelayAuth`, `Deletion`), NIP-40 (`Expiration`), and the self-check
/// against the published vectors (`BrigliaLinkSelfCheck`). The envelope,
/// the control codec and the stream state machine arrive in stage S3.
public enum BrigliaLink {
    public static let protocolVersion = 1
}
