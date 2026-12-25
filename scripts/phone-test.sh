#!/bin/bash
# Checks hands_phone against a booted simulator: record a flow, replay it, a failed check stops the steps after it,
# a missing value, a refused Share, an app that left the front, and a runner killed part-way that comes back.
# It runs its own test server with its own files, so the real Hands app and any iPhone are left alone.
#
#   scripts/phone-test.sh <booted simulator UDID>
#
# Options (environment): HANDS_BUILD (default ~/Library/Caches/hands-build), as in scripts/bundle.sh.
set -uo pipefail

SIM="${1:?Give the UDID of a booted simulator (xcrun simctl list devices booted).}"
xcrun simctl list devices booted | grep -q "($SIM) (Booted)" || { echo "$SIM is not a booted simulator. This test never runs on a real iPhone."; exit 2; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${HANDS_BUILD:-$HOME/Library/Caches/hands-build}"
swift build -c release --package-path "$ROOT" --scratch-path "$BUILD" 2>&1 | grep -E "error|Build complete" || exit 1
BIN="$(swift build -c release --package-path "$ROOT" --scratch-path "$BUILD" --show-bin-path)"
# A bare binary looks for the runner's source beside itself.
rsync -a --delete --exclude '._*' --exclude xcuserdata --exclude project.yml "$ROOT/ios/HandsPhone" "$BIN/"

export HANDS_SUPPORT_DIR="$(mktemp -d)"
"$BIN/Hands" --serve >"$HANDS_SUPPORT_DIR/serve.log" 2>&1 &
SERVER=$!
trap '"$BIN/Hands" phone --disconnect >/dev/null 2>&1; kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null; rm -rf "$HANDS_SUPPORT_DIR"' EXIT
sleep 1

phone() { "$BIN/Hands" phone --device "$SIM" "$@" 2>&1; }
FAILED=0
check() {   # name, text that must appear, text that must not appear, output
    if grep -qF -- "$2" <<<"$4" && { [ -z "$3" ] || ! grep -qF -- "$3" <<<"$4"; }; then echo "ok    $1"
    else echo "FAIL  $1"; echo "$4" | head -5 | sed 's/^/        /'; FAILED=1; fi
}

SETTINGS='{"type":"open","app":"com.apple.Preferences","restart":true}'
OUT=$(phone --save-flow phone-test --vars '{"row":"General","check":"About"}' "[$SETTINGS,{\"type\":\"tap\",\"label\":\"{{row}}\"},{\"type\":\"expect\",\"label\":\"{{check}}\"}]")
check "record a flow" 'saved these steps as the flow "phone-test"' "Error" "$OUT"

OUT=$(phone --flow phone-test --vars '{"row":"Accessibility","check":"Motion"}')
check "replay it with other values" 'saw "Motion"' "Error" "$OUT"

OUT=$(phone --flow phone-test --vars '{"row":"General","check":"No such row"}' '[{"type":"home"}]')
check "a failed check stops the steps after it" "Step 3 of 4 failed" "went to the Home Screen" "$OUT"

OUT=$(phone --flow phone-test --vars '{"row":"General"}')
check "a missing value is refused before anything runs" "No value for {{check}}" "opened" "$OUT"

xcrun simctl openurl "$SIM" "https://example.com" && sleep 4
phone '[{"type":"open","app":"com.apple.mobilesafari"}]' >/dev/null
phone '[{"type":"tap","label":"Close"}]' >/dev/null    # Safari's first-run tip, when it shows
OUT=$(phone '[{"type":"tap","label":"More","role":"button"},{"type":"tap","label":"Share"},{"type":"home"}]')
check "Share is refused without the user's go-ahead" 'BLOCKED: refused to tap "Share"' "went to the Home Screen" "$OUT"

OUT=$(phone "[$SETTINGS,{\"type\":\"home\"},{\"type\":\"tap\",\"x\":200,\"y\":400}]")
check "a step for an app that left the front is refused" "is no longer in front" "tapped" "$OUT"

(sleep 9; pkill -9 -f "$SIM.*HandsPhoneRunner-Runner") &
OUT=$(phone "[$SETTINGS,{\"type\":\"tap\",\"label\":\"General\"},{\"type\":\"expect\",\"label\":\"Never There\",\"seconds\":25},{\"type\":\"tap\",\"label\":\"About\"}]")
check "a runner killed part-way is reported, with how far it got" "Step 3 of 4 didn't finish: Lost" 'tapped "About"' "$OUT"
OUT=$(phone '[{"type":"tap","label":"About"},{"type":"expect","label":"Model Name"}]')
check "the next call starts it again, back in the same app" 'saw "Model Name"' "Error" "$OUT"

OUT=$(phone "[$SETTINGS,{\"type\":\"tap\",\"label\":\"Accessibility\"},{\"type\":\"tap\",\"label\":\"Motion\"},{\"type\":\"expect\",\"label\":\"Reduce Motion\",\"value\":\"off\"}]")
check "a switch's value is checked as on or off" 'saw "Reduce Motion"' "Error" "$OUT"

OUT=$(phone --disconnect)
check "disconnect" "Disconnected from" "Error" "$OUT"
exit $FAILED
