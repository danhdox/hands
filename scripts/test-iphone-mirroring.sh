#!/usr/bin/env bash
set -euo pipefail

HANDS_BIN="${HANDS_BIN:-hands}"
LOG_FILE="$HOME/Library/Application Support/Hands/actions.jsonl"

echo "1) Checking Hands daemon..."
"$HANDS_BIN" ping

echo
echo "2) Checking disconnect guard (non-existent app must refuse to act, never click desktop)..."
if "$HANDS_BIN" act --app "NonExistentMirroringTestApp" --dry-run '[{"type":"click","x":100,"y":100}]' >/dev/null 2>&1; then
  echo "FAIL: expected refusal for missing window"
  exit 1
else
  echo "PASS: refused to act on missing window"
fi

echo
echo "3) Checking iPhone Mirroring window..."
WIN_OUT="$("$HANDS_BIN" windows)"
echo "$WIN_OUT" | grep -i "iPhone Mirroring" || {
  echo "SKIP: iPhone Mirroring is not currently connected. Open iPhone Mirroring and re-run."
  exit 0
}

echo
echo "4) Taking fresh screenshot of iPhone Mirroring..."
"$HANDS_BIN" look --app "iPhone Mirroring"

echo
echo "5) Running dry-run click & scroll checks (validates AXIsProcessTrusted, live bounds, and forbidden-button guard)..."
"$HANDS_BIN" act --app "iPhone Mirroring" --dry-run '[{"type":"click","x":170,"y":380}]'
"$HANDS_BIN" act --app "iPhone Mirroring" --dry-run '[{"type":"scroll","dy":6}]'

echo
echo "6) Verifying per-step audit log ($LOG_FILE)..."
if [[ -f "$LOG_FILE" ]]; then
  tail -n 3 "$LOG_FILE"
else
  echo "FAIL: $LOG_FILE was not created"
  exit 1
fi

echo
echo "All safe checks passed!"
echo "For a harmless live test, open iOS Settings -> General -> About on iPhone Mirroring and run:"
echo "  hands act --app \"iPhone Mirroring\" '[{\"type\":\"scroll\",\"dy\":8}]'"
