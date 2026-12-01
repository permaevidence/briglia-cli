# Legacy request compatibility gate

P0 review-2 safeguards are under verification. Do not start P1 until independent
review accepts both the wire and lifecycle gates and their frozen references.

The original `darwin-arm64.json` and `linux-aarch64.json` are unchanged historical
v1 evidence from `d4767d9`: 36 **no-tools** requests, bodies and targets only.
They are not the P1 gate. Never overwrite them.

The v2 gate builds release source `4dd86133de03b484bed62fb81ce59935b89a7de8`
and the candidate on the **same current compiler/platform**, in disposable Git
worktrees, with the same test instrumentation. It compares two fresh processes
per build, then compares reference to candidate. No platform is skipped.

```sh
python3 scripts/chat_wire_baseline_test.py
python3 scripts/chat_wire_baseline.py
# Enforce the committed reference for local Apple Swift 6.3:
python3 scripts/chat_wire_baseline.py --baseline scripts/fixtures/chat-wire/local-darwin-arm64-r2.json
# Recording ALWAYS builds the pinned source, even after production changes:
python3 scripts/chat_wire_baseline.py --record /tmp/new-reviewed-reference.json
```

`--record` refuses overwrite. `--save-reference PATH` saves the pinned reference
while also comparing the candidate. CI runs the differential gate as a mandatory
step in both existing platform jobs, and retains the exact pinned reference as
an artifact. Branch protection configuration is separate from workflow execution.
`--scratch-root PATH` optionally retains Swift compilation caches.

## Precisely bounded instrumentation

The reference worktree receives only the capture parser, capture/affinity test
file and wire driver, plus hidden command registration. Their hashes are recorded. Historical frozen hashes describe the drivers that
created that evidence; newer drivers must match its bodies, headers and inventory
without regenerating it. Driver/comparator changes still require independent review.
The candidate retains all its production changes (including Utilities, Resources,
Package.swift and non-test CLI files); no production directories are replaced.

One explicitly checked OpenRouter endpoint literal is replaced **only in both
disposable builds**, using the loopback URL supplied by the driver. This exercises
`LLMProvider.openRouter`, provider preferences, Anthropic cache control, reasoning,
and headers without paid traffic. A missing or changed literal fails the gate.
A test-only flag is enabled only in those disposable copies; an environment
variable cannot enable OpenRouter in an ordinary selftest build. The ordinary
production source and installed binary are untouched. These are instrumented
release-source captures, **not unchanged shipped-binary captures**.

Inputs explicitly select the synthetic Google Workspace provider (no installed-CLI
inference or Google requests). Inputs fix the clock, synthetic names/key/context, UUIDs, salt, nonce and isolated
storage path. The driver exclusively creates `/tmp/briglia-chat-wire-fixture-v2`
and removes only its own directory. Concurrent/stale-directory collisions fail;
do not run this driver concurrently on the same host. It uses in-memory preference
overrides and isolated XDG secrets, never real credentials.

Comparison never parses/re-encodes request JSON. Base64 preserves the body bytes
without putting the reserved harness prefix in tracked files. Two substitutions
are narrowly defined and recorded:

* The captured `Host` value must equal this server's exact loopback authority;
  replace only its ephemeral port with `<capture-port>`.
* Replace at most one exact JSON-escaped `LandingZone.scratchReposRoot` absolute
  path with `/__fixture_home__/Documents/Briglia/scratch/repos`. It must equal an independent Foundation home-directory calculation plus the fixed suffix
  (Python and Foundation can resolve home differently in CI);
  the exact expected replacement count is checked and compared. All other paths are fixed.

Every other body byte, target and lowercased header key/value is compared, including
added/removed headers. Content-Length is validated against the original raw body
before substitution, then omitted as redundant. POST and credential routing also
have independent Swift assertions. No affinity value is masked.

## Matrix

The six original model IDs remain: `glm-5.3`, `kimi-k3`, `kimi-k2.7-code`,
`qwen3.8-max`, `custom-model`, `local-model`. Instrumented builds add actual
OpenRouter routing for `anthropic/claude-sonnet-4`: 7 models × 13 cases = 91.
Ordinary selftest builds run 78 cases with no OpenRouter traffic.

| Suffix | Scenario |
| --- | --- |
| 0 | Plain input; bare endpoint |
| 1 | Stored two-tool history/reasoning; forced-final instruction; `/v1/` |
| 2 | Historical annotation/next-turn replay; hostile text; summary tail |
| 3 | Reasoning from mismatching model/gateway |
| 4 | Current-round tool image and legacy synthetic user-role media |
| 5 | Rasterized PDF page (PNG), not raw PDF |
| 6 | Real default AvailableTools schemas, user skill, structured persona, calendar/email, chunk summary, current user ID, system tail |
| 7 | Populated main with subagents disabled |
| 8 | Populated main with deferred MCP summary and proxy tools |
| 9 | Populated main with a current-round, two-message typed batch and attachment path; canonical users last in history |
| 10 | Populated main with positively matching model AND gateway provenance for historical tool and final reasoning |
| 11 | Chat profile URL entered as `/v1/responses`; legacy result is `/v1/responses/v1/chat/completions` (OpenRouter's fixed endpoint is unaffected) |
| 12 | Text-only model + image tool output; missing OCR credentials produce the existing explicit inspect-media placeholder without inline image bytes |

Serialization fixtures do not claim to drive the ConversationManager delivery
acknowledgement, pruning decisions, usage watermarks or persistence/rehydration.
Archive/probe/subagent execution and shipped-client/Mind tests remain required.

## Independent affinity derivation

```python
import hashlib, hmac, struct
fingerprint = hashlib.sha256(b"synthetic-wire-key").digest()
lane = b"main:33333333-3333-4333-8333-333333333333"
message = b"briglia-affinity-v1" + b"".join(struct.pack(">I", len(p)) + p for p in (fingerprint, lane))
print(hmac.new(bytes(range(32)), message, hashlib.sha256).hexdigest()[:32])
# 772be81ca4a295114141686608dd0b89
```

Every P1 review must inspect diffs from `d4767d9` to the driver, comparator and
fixture directory. Later changes must be justified, reviewed and additive where
possible, with pinned-source provenance. Never change SOURCE or regenerate from
a changed candidate merely to make a gate pass. This gate cannot protect against
a reviewer accepting weakened fixtures or comparison logic.

Review-2 adds suffixes 11–12. The original 77 cases must still match their
previous frozen references; additions do not authorize changing those bytes.
CI references are compiler-specific; an image/compiler upgrade fails explicitly
and requires a reviewed pinned-SOURCE re-record. CI must pass `--baseline` in
addition to its current reference-versus-candidate comparison. Never re-record
from the candidate or silently update a file after a comparison failure.

## Chronology (R0, 2026-09-16)

`chronology_wire_migration.py` (rule `chronology-r1.json`) is chained after the
reasoning_history removal: exactly the 35 requests whose history carries the
assistant reply gain one `[Turn metadata]\nAssistant reply time: 22:13` system
message right after it (the Anthropic cache breakpoint moves onto the note when
the reply was the last history message). Bodies are re-serialized byte for byte
and refused otherwise; the other 56 requests are still compared unchanged.

## Web subagent R2 (default on + reply policy, 2026-09-17)

`web_subagent_r2_wire_migration.py` (rule `web-subagent-r2.json`) is chained after
the chronology notes. All 91 requests gain the one reviewed reply-policy line for
"find" requests, on its own line right after the Markdown line of the reply-style
section (unconditional in the prompt builder). The 28 tool-carrying requests with
subagents on (indices 6, 8, 9, 10 of every model) additionally lose `web_search`
and `web_research_sweep` at the head of the tools array, get the switch-on
`web_fetch` / `Agent` / `subagent_manage` function objects (each asserted against
the exact pre-R2 object first) and swap the legacy web bullet for the delegation
bullet; the 7 requests at index 7 (subagents off, O5) keep the legacy tools and
bullet byte for byte. Bodies are re-serialized byte for byte and refused
otherwise; a second application is refused. The candidate's `/websubagent off`
surface is proven separately by the Web selftest against the legacy statics.

## Explicit image send (r11, 2026-09-25)

`image_explicit_send_migration.py` (rule `image-explicit-send-r1.json`) is chained
after the r10 AGENTS.md bullet. generate_image no longer sends its image to the
user after the turn; the model shares it with send_document_to_chat. In the 35
requests that carry the (Gemini) generate_image schema, the description's sentence
"The generated image will be sent to the user in the chat." is swapped, in place
between its fixed neighbours, for "The image is saved and shown to you; it is not
sent to the user automatically — use send_document_to_chat to share it." The other
56 bodies carry no generate_image and are compared unchanged; lifecycle reverses
the swap on the 16 candidate captures that carry it (the pinned SOURCE's
`loop-exhausted-1` is absent from the candidate since r4) before the r10→r3 chain. Bodies are re-serialized
byte for byte and refused otherwise; a second application is refused. The OpenAI
and OpenRouter schema variants gain or swap the same sentence but appear in no
frozen capture (the OpenAI one is pinned by `image_schema_contract_test.py`).

## Stored OpenRouter key, one reviewed refusal (phone polish Part B, 2026-11-30)

Every model request now passes a readiness backstop that reads the stored
settings, and an OpenRouter setup needs a stored key (as the startup rules
always required). The driver used to give its OpenRouter fixtures a key in
memory only. Since Part B, `anthropic_claude-sonnet-4-0` … `-11` store the
same synthetic key, plus a synthetic OpenAI voice key and a Gemini image
key: with an OpenRouter key alone, today's media routing moves
`generate_image` (GPT Image 2.5 through OpenRouter) and `transcribe_media`
(OpenRouter) to their OpenRouter variants on the tool-bearing fixtures
6-10, features newer than the pinned reference; the voice and Gemini keys
keep both tools on the reviewed routes. The pinned reference built with
this driver still equals all 91 frozen fixtures, and the candidate's other
90 bodies, targets and headers match it byte for byte.
`anthropic_claude-sonnet-4-12` (text only) stores none, as before: with a
stored key its image would first go to an OpenRouter vision-preprocessing
request, changing the capture. Its state (OpenRouter selected, no key
stored) is one the startup rules refused, and a build with the backstop
refuses its request before anything is sent. The driver records that in
`refused.json`; `chat_wire_baseline.py` accepts exactly that refusal, from
the candidate only, with zero requests sent, and compares the candidate on
the other 90. The pinned reference refuses nothing and the frozen
comparison keeps all 91. Re-recording -12 with a stored key was rejected:
it would replace a frozen capture of an unchanged request with a different
request flow, and the old state is no longer one a running Briglia sends.
`__setup-mode-selftest` SX33 checks the refusal directly.
