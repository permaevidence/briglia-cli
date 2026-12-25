# Computer directory and assistant picker

This is a codec contract. The library advertises nothing, performs no mutation and owns no directory, membership, grant or operation store. Use the existing authenticated Link envelope, encryption, streams, acknowledgements and recovery. No new `ControlType`, `RequestClass`, `PhoneEffect` or `AssistantEffect` cases are needed.

## Negotiation and routing

| Sender → receiver | Control | Delivery | Meaning |
| --- | --- | --- | --- |
| Phone → paired main | `state_get` with `sections:["assistants"], caps:["computer_v1"]` | durable inquiry | Discover the computer and fetch its complete directory |
| Phone → selected assistant | `state_get` with `sections:["providers"], caps:["picker_v2"]` | durable inquiry | Discover and fetch the complete picker for that chat |
| Phone → same assistant | `state_get` with `sections:["hosts"], caps:["picker_v2"], host_query` | durable inquiry | Fetch companies for a proposed OpenRouter model after picker discovery |
| Assistant → requesting phone | `state` with matching `id`, `v:1`, `sections` | durable, unnumbered | Existing section members plus the requested structured member |
| Phone → main | `command` with `operation` | numbered mutation | Create, edit, delete or enroll |
| Phone → selected assistant | `command` with `operation` | numbered mutation | Apply one complete picker selection |
| Assistant → requesting phone | `provider_result` with `operation` | numbered | Replayable outcome for the request, including refusals |
| Main → requesting phone | `state` with top-level `grant` | ephemeral, unnumbered | Secret enrollment offer only |

Use `AssistantDiscovery.directoryRequest(id:)` and `pickerRequest(id:)` independently. Existing section and capability lists still allow up to eight elements each. Capability words are tokens of at most 32 bytes. A cap applies to this inquiry only. Existing `updates_ui` behavior is unchanged. Check both section and cap with `wantsDirectory` or `wantsPicker`. A server may append an extension with `adding(_:to:for:)` only when the corresponding handlers and prerequisites are active. Preserve legacy members, including `assistants.lines`, in order. If the extension cannot fit, keep the original response. Never send a partial roster or partial picker.

Use `directory(in:for:main:minimumRevision:)`, `snapshot(in:for:assistant:computerKey:target:)` and `hosts(in:for:assistant:)` with the outstanding inquiry and authenticated peer. Pass known identities captured when opening the sheet. Use fresh inquiry IDs and discard superseded answers. These readers return nil for absent or omitted sections or missing extensions and throw for malformed or mismatched data. The ordinary `state` reader deliberately leaves legacy section bodies open. Only a valid, correlated structured reply enables its feature. A version, display text, previous connection or other capability is insufficient. Without support hide new controls, retain the legacy provider page and `route_set`, and keep chatting. Sending a new numbered shape to an older parser can leave a stream gap.

For local clients negotiate `computer_v1` through the host features and setup API, and gate picker support separately. Use the same inner JSON records, operation IDs, preconditions and outcome semantics with the local authenticated caller and explicit profile. The Link wrapper and phone pairing epoch apply only to Link. Keep previous setup API shapes available. The host decides whether creation is available, including whether the installed host can run several assistants.

## Common types

Tables list required fields unless marked `?`. Omit optional fields entirely. Extension records are closed and reject extra fields, duplicate names, nulls and wrong types. Parse bytes with `LinkJSON` before any dictionary conversion. Use the typed initializers and their `json` projections for a deterministic field order. Wire identifiers compare byte for byte. Never include API keys, account tokens, endpoint URLs, raw errors or arbitrary metadata. Project only safe labels and IDs. A syntax check cannot recognize every credential in a string.

| Type | Bounds |
| --- | --- |
| Token | 1–64 ASCII bytes from letters, digits, underscore, dot and hyphen unless otherwise specified |
| Positive | Integer 1 through 9,007,199,254,740,991 |
| Key | Valid `LinkPublicKey`, 64 lowercase hex characters |
| Display(N) | 1–N UTF-8 bytes, no surrounding whitespace, control characters or newlines |
| Name | Display(1024), at most 40 Swift characters, excluding `confirm` case-insensitively |
| Character | `bree`, `ginger`, `tofu`, `domino`, `rigatoni`, `hugo`, `mango`, `verdi` |
| Identity | `id` matching `[a-z0-9][a-z0-9-]{0,23}` excluding `all`, `shared`, `profiles`. Immutable `generation` token. Optional `key` when known. Main is `default` with mandatory computer key. Extras cannot use the main key. |
| Basis | Opaque 64 lowercase hex characters scoped to computer, target and picker inputs |
| Control | Existing reader cap 65,535 bytes, JSON depth 16, one actual wrap at most 60,000 bytes. Structured state builder caps the full compact control encoded as a JSON string at 24,000 bytes. |

## Directory

`sections.assistants.computer` is a `ComputerDirectory`.

| Field | Type and constraints |
| --- | --- |
| `v`, `complete` | Integer 1 and boolean true |
| `key`, `revision`, `name` | Authenticated paired main key, positive monotonic roster revision, computer Display(256). The name is what the user calls the computer, for display only. |
| `can_create`, `reason?` | Boolean. A false value requires `full`, `update_host`, `busy` or `unavailable`. True forbids a reason. Use `full` exactly at eight entries. |
| `entries` | 1–8 entries, main first. Unique IDs, generations, known keys, characters and lowercased names. |
| Entry | Identity fields inline plus `name` Name, `character` Character, `state` one of `working`, `free`, `off`, `failed` (did not start), `unknown`. A reader takes a state it does not know as `off` and keeps a character it does not know, a token of at most 64 bytes, for display only. |

Before pairing, scope an entry by computer key, profile ID and generation. After pairing also require the authenticated assistant key. A missing key never matches a known one on a write. Reusing an ID or name after deletion requires a new generation and independent link identity. Never identify an assistant by display name or character. Only the authenticated main can establish roster changes. Require a newer complete revision for membership changes. Equal revisions may refresh activity and the computer's name only. Missing, omitted, incomplete, invalid, stale or unreachable state never proves deletion or revocation. Keep disconnected chats readable. No contact means unreachable. Existing extra chats work independently while main is offline.

## Numbered operations and receipts

`AssistantOperation.request(id:on:)` checks the captured link and supplies its epoch to `request(id:pairing:)`. The closed shape is `{t:"command", id, pairing, operation}`. The legacy alternative still requires `line`. The two cannot be mixed. No line parsing or general command execution is part of this interface.

| Field | Meaning |
| --- | --- |
| `id` | Transport request token equal to the numbered envelope's item ID. Replies echo it and have their own stream item ID. |
| `pairing` | Positive epoch of the authenticated link, from `PhoneLink.pairingGeneration` and checked against `LinkDevice.pairingGeneration`. Separate from the wipe generation. |
| `operation.v`, `action` | Integer 1 for `create`, `edit`, `delete`, `enroll`. Integer 2 for `pick`. |
| `op_id` | Stable logical operation token, independent of the transport ID |
| `computer`, `target` | Main key and Identity object. Every operation includes both. |
| `revision` | Positive expected directory revision required for all v1 requests and forbidden for `pick` |

| Action | Target | Additional operation fields |
| --- | --- | --- |
| `create` | Main | `name` Name, `character` Character, `choice?` Choice against main's picker. Omit to inherit main's AI. Server allocates identity. |
| `edit` | Main or extra | `name?` Name, `character?` Character, at least one |
| `delete` | Extra only | `confirmed_name` Name matching the current name byte for byte, in addition to the immutable target and revision |
| `enroll` | Extra only | `device` public key of the phone's link to that extra, distinct from main and extra assistant keys |
| `pick` | Selected assistant with known key | `choice` Choice from that assistant's snapshot |

For deletion, apps show the named assistant and computer, what is deleted and retained, require local authentication and explicit named confirmation. Stop first. A failed stop prevents deletion. No automatic export or backup option in this operation. Keep files, shared accounts and normal room retention. Cancel deliveries queued to the deleted generation.

`AssistantOperationResult.reply(to:)` builds `{t:"provider_result", id, ok, code, pairing, operation}`. No legacy `state`, `status`, lines or secret fields. Inner result has `v`, `action`, `op_id`, `computer`, `target`, `code`, `revision?`. The outer code equals the inner code. `ok` is true exactly for `applied` and `pending`. Only `pick` allows `pending`. Failure words are `stale`, `conflict`, `unavailable`, `invalid`, `busy`, `revoked`, `failed`, `expired`, `name_taken`, `character_taken`, `stop_failed`, `update_host`, `full`.

Successful v1 replies require the committed revision, strictly newer except enrollment may keep the same revision. All picker and failed replies omit it. Successful create returns the new extra identity. Successful enrollment returns the same extra with a mandatory key, resolving an unknown key only. Other results echo the original target. Validate via `init(reply:for:assistant:pairing:)` before consuming.

### Commit and retry obligations

* Use `PhoneLink.request` and `AssistantLink.finishEffect` with the matching result outcome. Existing numbered receipt, gap, restart, wipe and replay rules apply unchanged. After compaction an acknowledgement can say only `accepted`. A started effect without proof can be `uncertain`.
* The host must authorize the authenticated caller and pairing, then look up the durable logical operation **before** checking mutable preconditions. Bind caller, pairing epoch, computer and `op_id` to the canonical operation bytes. A different body under that ID is a conflict. An identical retry returns the committed result. Atomically record or recover the effect and outcome across process loss. After an ambiguous transport outcome a client may resubmit the same operation under a fresh item ID. Ordinary Link retransmission keeps the original item and number.
* For new work, check `routes(to:)`, current authorization, generation, key, revision, availability, name and character under the commit lock. Use `matches(directory)` and, for explicit AI choices, `matches(snapshot, listing:)`. Check again at commit and at deferred application. Expose conflicts and stale choices and refresh state. A codec cannot guarantee authorization, atomicity or idempotence.

## Enrollment

The numbered request and receipt carry public information only. Main sends a separate secret with `AssistantEnrollment.grant(for:result:offer:now:)` via `AssistantLink.unnumbered` to the requesting phone alone. It travels in an ephemeral wrap and arrives as a notice. Never post it, enqueue it, include it in a result, chat, diagnostic or receipt, or log encoded controls or payloads. Control descriptions show only field names.

| Field | Type and constraints |
| --- | --- |
| Control | Exactly `t:"state"`, matching `id`, `v:1`, empty `sections:{}`, and `grant` |
| `grant.result` | Exact applied enrollment inner result |
| `grant.pairing`, `grant.device` | Positive main pairing epoch and requested extra device key |
| `grant.offer` | Canonical `PairingOffer.payload()` for the resolved assistant key. Up to 213 bytes, 16 secret bytes, 1–8 relays, name up to 48 bytes, expiry in Unix seconds strictly after now and at most 600 seconds ahead. |

Hold an early grant in memory only. Match both messages against the outstanding request and live main connection via `AssistantEnrollment.offer`. Consume once using the requested device key and normal pairing flow. A lost or expired offer requires a fresh enrollment operation and invalidation of the old grant. A retry of the original operation only recovers its public receipt.

Bind the pending grant to the main signer, current main pairing epoch, computer, extra ID, generation, key and intended redeeming device. Check membership before issuance, delivery, redemption and every resume, acceptance and subsequent delivery. Fail closed if membership cannot be read. Revocation invalidates unredeemed grants and inherited rights even for offline extras. A bare open pairing secret cannot enforce these checks. Existing main-paired phones inherit current and future assistants. Extra-only pairings retain that link until the computer is scanned.

## Picker

`sections.providers.picker` is a `PickerSnapshot`. Cap its compact JSON at 20,000 bytes. Use only configured, selectable public projections.

| Record | Fields and bounds |
| --- | --- |
| Context | `computer` main key, `target` Identity with known key, `basis` Basis. Include provider, model, effort, per-model host and relevant account/routing revisions in basis invalidation. |
| Snapshot | `v:2`, inline context, `providers` 0–32 unique providers, at most 128 model rows total, `active?` listed provider ID, `change?` Change |
| Provider | `id` one of `chatgpt`, `openai`, `opencode`, `openrouter` or `server:` plus a token. `label` Display(128), `models` 1–64 unique models, `model` listed ID, `effort` supported by that model. |
| Model | `id` 1–300 printable non-space ASCII bytes without `://`, `?` or `#`. `label` Display(256), `efforts` 1–8 unique efforts, `default_effort` one of them, `host?` saved Host, `preset?` company slug. |
| Effort | `default`, `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`. Offer only the exact advertised subset. |
| Host | Required exactly for OpenRouter models and selections. `automatic`, `default` (requires a preset), `remembered` (preserve an existing complex pin), or one company slug. Preset is OpenRouter-only. Slugs are lowercase tokens excluding policy words and `off`, `auto`, `none`, `clear`, `forget`. |
| Selection | `provider`, `model`, `effort`, `host?` as above. No partial edits. |
| Choice | `basis` Basis, `selection` Selection |
| Change | `op_id` token, `status` one of `pending`, `applied`, `stale`, `failed`, and `selection` Selection. Surface the pending or last outcome even when a stale selection is no longer available. |
| `host_query` | `v:2`, inline context and `model` proposed OpenRouter ID. Only with exactly the hosts section, picker cap, no outer provider or server filter. |
| `sections.hosts.proposed` | `query` exact echoed host query. Success requires `model` matching Model with host and `rows` 0–40 unique company rows. Failure carries only `query` and `failure` one of `unavailable`, `timeout`, `stale`, `invalid`. |
| Company row | `slug` company slug, `name` Display(64), `degraded` boolean |

Use `PickerHostQuery.request(id:)` for inactive or manually entered models too. Scope lookup to the captured target and basis. Keep the existing priced hosts listing separate. `PickerSnapshot.accepts` checks exact model efforts and host eligibility. A manually entered model requires a matching successful proposed listing. A new company must be listed. Revalidate against live routing data at commit. While busy defer the whole choice, then notify every client to refresh on pending and settlement.

## Integration checklist

* Server dispatch in `PhoneLinkService.takeRequest` must recognize `.command` with `operation` before the legacy line handler. Decode using `AssistantOperation(request:assistant:pairing:)` with the receiving assistant key and authenticated signer's current epoch, then switch on the five typed actions. Never forward a typed request to a command-line parser. In `PhoneStateSnapshot.build`, recognize the opted-in assistants and providers sections and handle `host_query` separately from the legacy active-model listing. No switch changes in Link admission, effect settlement or replay.
* Clients must distinguish `.notice(.state)` carrying `grant` before ordinary state handling. Route structured state by outstanding request and authenticated link. Handle numbered `.show` controls of type `.providerResult` with `operation` before legacy provider results. Advance storage and acknowledgement normally, keeping the receipt out of chat text. Invalidate affected views on `state_changed` and refresh on reconnect.
* Local setup API adapters must bind the same immutable identities, negotiate host support, and apply the same authorization, revision, conflict, picker and retry rules. No capability should be advertised until its entire path works.
* Independent `BrigliaLinkSelfCheck` groups are `directory`, `operations` (including enrollment and numbered replay) and `picker`. They require no vector files.
