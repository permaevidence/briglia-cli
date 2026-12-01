# Starting with no AI provider (setup mode)

A Briglia that starts with no usable main AI provider no longer exits with
"Please configure …". It starts in **setup mode** and stays reachable so a
provider can be added from the computer (`briglia menu`, setup-api) or the
phone app (Settings → Provider).

**Ready means today's startup rules** (`ProviderReadiness.problem`), on one
settings snapshot: OpenRouter needs its key; a local server needs a model
(no key: Ollama, LM Studio and keyless named servers run on this carrier);
an OpenAI-compatible endpoint needs an address, a model and a key, except
the Sign in with ChatGPT route. Any other startup failure still exits.

**In setup mode** Telegram, the app socket, the phone link, the settings
owner and the slash commands run. Nothing that can call a model starts:
the archive block, email polling, the upgrade preset pass, reminders,
watchers, background job notices and scratch-disk warnings wait.
Crash-recovery data (buffered attachments, the mid-turn queue, an
interrupted turn, a recovered wake, job records, ambient triggers) is kept
on disk and not executed. A message is saved and answered with one fixed
reply (English, then Italian) and is a completed exchange: resend it after
setup. `/prune`, `/pulisci` and the app's prune button answer that there
is nothing to summarize. `/status` and `briglia doctor` say setup mode.

**Switching to full mode** happens once, in the same process: after a
settings commit, or after two poll-loop looks about a second apart for a
hand edit. While it runs (`.starting`) messages keep the setup behaviour
and `/restart`, `/upgrade`, `/deleteuserdata`, Mind restore, `/prune` and
settings commits wait or refuse; so does every other command (from
Telegram, its buttons, the app, the phone or the terminal) except `/status`,
`/commands` and `/prune`, which answers with the setup-mode text. The switch
itself waits for a command already running to finish.

**One admission for the switch.** Every entry that can write durable state
while the switch can run passes `beginSwitchSensitive()` (commands from every
channel, recognised on the trimmed first word as dispatch does; Telegram taps,
including a managed-bot confirmation and its follow-up; the app and terminal
stop; the menu's Assistants actions; a managed-bot creation for its whole run;
the poll loop's bot switch, token rotation and charge settlement, and the
detached cost lookup it starts, for that lookup's whole run; `/status`'s spend
line; a phone link reset). It refuses while the switch runs and is otherwise
counted; the switch does not start while the count is non-zero. `/status`
still answers during the switch, without its spend line (reading the charge
ledger repairs records). The settings writer refuses during the switch under
its token before any durable preparation (invalidation flush, staging,
identity reservation), and the switch does not start while the token is
held; the restore gate holds against the switch in both orders as before.
Message intake keeps the setup-mode behaviour by design; a command from a new
channel still records that channel as the latest one, and saving an intake
message may certify detached-job deliveries already proved by the saved
history (monotonic: it marks, never executes, owed work). Background work a
command starts and that outlives it and writes what the switch reads (the
`/switchbot` discovery, the `/upgrade` coordinator) holds the admission for
its whole run. A ChatGPT sign-in in progress does not: it writes only a
pending marker (and, for Sign in with ChatGPT, a host reservation), which
activates nothing; the login itself is published only through the settings
writer, which refuses during the switch; the bot-identity refresh waits for a running switch before it writes; the
summary-retention idle pass is blocked during the switch and scheduled again
when it ends. One deliberate exception: the app's "cancel the waiting change"
button cancels a staged settings change directly (no token, no admission); it
only removes staged work, refuses an active change, and staged work cannot
start during the switch. The credentials are refreshed first, then
the skipped steps run in normal boot order and the kept recovery data is
executed.

**The backstop.** Every model request but a setup check of a key or server
being added passes `ProviderReadiness.backstop` (in
`SessionAffinity.headers` / `decorate` and at the top of
`generateResponse`) and is refused with `ProviderNotReady` when the stored
settings are not ready. `scripts/model_request_scan.py` fails CI if a
decorator loses it.

**No way back to setup mode while running.** Removing the last usable
provider through Briglia is refused ("This is the AI provider Briglia is
using, and no other is set up. Add or choose another one first.") at the
settings writer, Sign in with ChatGPT sign-out (before it stops anything),
`/provider`, named-server activation and `/model`. Offline (no running
Briglia) it is allowed; the next start is setup mode. Disclosed exceptions:
a hand edit of `secrets.json` (including one in the moment between the
start's first readiness look and `configure()`: a start that found a
provider stays in full mode) and a `/deleteuserdata` that clears this
assistant's ChatGPT selection leave a running Briglia unable to answer
(`/status` and doctor say to restart it); a ChatGPT sign-out that leaves
the settings ready keeps today's sign-in errors. `/deleteuserdata` adds one
line saying which happened: "signed out" only when a live login was signed
out, "no longer uses the shared login" only when this assistant used the
shared login and it stays usable for the other assistants, and nothing when
no login was found. In full mode
the alert a refused request opens clears at the poll loop's look once the
settings are ready again.

**Tests:** `briglia __setup-mode-selftest` (isolated child),
`__multi-assistant-selftest --only setupwipe`, `__siwc-selftest --only
c-wipe`, and the planted bugs in `scripts/phone_setup_mode_break_test.py`.
