#!/bin/bash
# Withdraw the newest Briglia CLI release: the one before it is offered again.
#
# A published release is immutable, its files and its tag stay. Only GitHub's
# "latest" mark goes back to an earlier release, and with it everything that
# asks for the newest version: the installer, /upgrade and the automatic
# update. A computer that already has the withdrawn version keeps it until a
# newer one is released.
#
# Two things a withdrawal can't do:
# - An update that has already asked for the newest version goes on with it.
# - A computer that has once accepted the withdrawn version's number never
#   goes below it, also when it didn't install it. Until a newer version is
#   out it says that it couldn't check for updates.
# So a withdrawal gains time. What repairs it is the next release, with a
# higher number.
#
# Env (required): GH_TOKEN, REPO (owner/name), WITHDRAW (0.2.90),
#                 OFFER (0.2.89), EXPECTED_PUBKEY (pem path)
# Env (optional): CHANNEL (default briglia-cli),
#                 GH_API_URL (default https://api.github.com),
#                 RELEASE_BASE_URL (default https://github.com/$REPO),
#                 ATTEMPTS / RETRY_SLEEP (default 30 / 10: the public
#                 "latest" address follows with a delay)
#
# Exit 0 only when the public address serves the signed envelope of OFFER.
# Can be run again. The token is only ever placed in a request header.
set -euo pipefail

: "${GH_TOKEN:?GH_TOKEN is required}"
: "${REPO:?REPO is required}"
: "${WITHDRAW:?WITHDRAW is required}"
: "${OFFER:?OFFER is required}"
: "${EXPECTED_PUBKEY:?EXPECTED_PUBKEY is required}"
CHANNEL="${CHANNEL:-briglia-cli}"
API="${GH_API_URL:-https://api.github.com}"
BASE="${RELEASE_BASE_URL:-https://github.com/$REPO}"
ATTEMPTS="${ATTEMPTS:-30}"
RETRY_SLEEP="${RETRY_SLEEP:-10}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for v in "$WITHDRAW" "$OFFER"; do
    [[ "$v" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "✖ '$v' is not a version like 0.2.90"; exit 1; }
done
python3 -c 'import sys
old, new = (tuple(map(int, v.split("."))) for v in sys.argv[1:])
sys.exit(old >= new)' "$OFFER" "$WITHDRAW" || { echo "✖ $OFFER is not older than $WITHDRAW"; exit 1; }
[ -f "$EXPECTED_PUBKEY" ] || { echo "✖ committed expected public key missing: $EXPECTED_PUBKEY"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Never fails by itself: the HTTP status is in $STATUS (000: no answer), the body in $BODY.
api() {
    local method="$1" url="$2"; shift 2
    BODY="$WORK/body.$RANDOM$RANDOM"
    STATUS="$(curl -sS -o "$BODY" -w '%{http_code}' -X "$method" \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        "$@" "$url" 2>/dev/null || echo 000)"
}
jget() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$1" "$2"; }
latest() {
    api GET "$API/repos/$REPO/releases/latest"
    [ "$STATUS" = "200" ] && jget "$BODY" tag_name || echo "unknown (HTTP $STATUS)"
}
release() {
    api GET "$API/repos/$REPO/releases/tags/v$1"
    [ "$STATUS" = "200" ] || { echo "✖ no published release v$1 (HTTP $STATUS)"; exit 1; }
    [ "$(jget "$BODY" draft)" = "False" ] && [ "$(jget "$BODY" prerelease)" = "False" ] || {
        echo "✖ v$1 is a draft or a pre-release"; exit 1; }
}

release "$WITHDRAW"; WITHDRAW_ID="$(jget "$BODY" id)"; WITHDRAW_NAME="$(jget "$BODY" name)"
release "$OFFER"; OFFER_ID="$(jget "$BODY" id)"
case "$(jget "$BODY" name)" in
    *"(withdrawn)"*) echo "✖ v$OFFER was withdrawn itself — name an earlier version"; exit 1;;
esac

# What is offered again must be ours and still valid for a while, or computers would refuse it.
curl -fsSL --max-filesize 131072 -o "$WORK/offer.sig.json" "$BASE/releases/download/v$OFFER/manifest.sig.json" || {
    echo "✖ the signed envelope of v$OFFER cannot be downloaded"; exit 1; }
"$HERE/verify-envelope.sh" "$WORK/offer.sig.json" "$EXPECTED_PUBKEY" "$CHANNEL" "$WORK/offer.json" || {
    echo "✖ the envelope of v$OFFER does not authenticate against the committed key"; exit 1; }
python3 - "$WORK/offer.json" "$OFFER" <<'PYEOF'
import datetime, json, sys
manifest = json.load(open(sys.argv[1]))
if manifest["version"] != sys.argv[2]:
    sys.exit(f"✖ the envelope of v{sys.argv[2]} is for version {manifest['version']}")
expires = datetime.datetime.strptime(manifest["expires"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
if expires < datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=14):
    sys.exit(f"✖ the signed information of v{sys.argv[2]} is only valid until {manifest['expires']}")
PYEOF

NOW="$(latest)"
case "$NOW" in
    "v$WITHDRAW")
        api PATCH "$API/repos/$REPO/releases/$OFFER_ID" -H "Content-Type: application/json" --data-binary '{"make_latest":"true"}'
        PATCHED="$STATUS"
        NOW="$(latest)"
        [ "$NOW" = "v$OFFER" ] || { echo "✖ NOT WITHDRAWN: the change answered HTTP $PATCHED, the newest release is still $NOW"; exit 1; }
        ;;
    "v$OFFER") echo "v$OFFER is already the newest release" ;;
    *) echo "✖ the newest release is $NOW, not v$WITHDRAW — nothing changed"; exit 1 ;;
esac

# So that it is never offered again by a later withdrawal. A failure here doesn't bring it back.
MARKED=1
case "$WITHDRAW_NAME" in
    *"(withdrawn)"*) ;;
    *)  python3 -c 'import json,sys; print(json.dumps({"make_latest": "false", "name": (sys.argv[1] or "Briglia CLI " + sys.argv[2]) + " (withdrawn)"}))' \
            "$WITHDRAW_NAME" "$WITHDRAW" > "$WORK/name.json"
        api PATCH "$API/repos/$REPO/releases/$WITHDRAW_ID" -H "Content-Type: application/json" --data-binary @"$WORK/name.json"
        case "$STATUS $(jget "$BODY" name 2>/dev/null)" in "200 "*"(withdrawn)"*) ;; *) MARKED=0 ;; esac ;;
esac

for ((i = 1; i <= ATTEMPTS; i++)); do
    if curl -fsSL --max-filesize 131072 -o "$WORK/live.sig.json" "$BASE/releases/latest/download/manifest.sig.json" \
        && cmp -s "$WORK/live.sig.json" "$WORK/offer.sig.json"; then
        [ "$(latest)" = "v$OFFER" ] || { echo "✖ the newest release changed again"; exit 1; }
        echo "✔ v$WITHDRAW is withdrawn, v$OFFER is offered again"
        [ "$MARKED" = 1 ] || { echo "✖ only its title doesn't say (withdrawn) yet — run this again"; exit 1; }
        exit 0
    fi
    [ "$i" = "$ATTEMPTS" ] || sleep "$RETRY_SLEEP"
done
echo "✖ v$OFFER is marked as newest, but the public address still serves another version — run this again"
exit 1
