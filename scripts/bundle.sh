#!/bin/bash
# Builds Hands and installs a signed app at ~/Applications/Hands.app.
# Build output lives in ~/Library/Caches so it stays on an internal APFS disk
# (external exFAT drives add ._ files that break code signing).
#
# Options (environment):
#   HANDS_SIGN_IDENTITY  codesigning identity (default: first "Apple Development" one, else ad-hoc)
#   HANDS_BUNDLE_ID      bundle identifier (default: the one in Resources/Info.plist)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Personal overrides (e.g. HANDS_BUNDLE_ID) can live in ~/.config/hands/env.
[ -f "$HOME/.config/hands/env" ] && source "$HOME/.config/hands/env"
BUILD="$HOME/Library/Caches/hands-build"
APP="$HOME/Applications/Hands.app"

# A stable signing identity keeps macOS permission grants across rebuilds.
IDENTITY="${HANDS_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep "Apple Development" | head -1 | awk '{print $2}')}"
IDENTITY="${IDENTITY:--}"

swift build -c release --package-path "$ROOT" --scratch-path "$BUILD"
BIN_DIR="$(swift build -c release --package-path "$ROOT" --scratch-path "$BUILD" --show-bin-path)"

# Stop only the app. `Hands --mcp` helpers belong to open agent sessions and reconnect to the new app by themselves.
for PID in $(pgrep -x Hands || true); do
  case "$(ps -o args= -p "$PID")" in *" --"*) ;; *) kill "$PID" 2>/dev/null || true ;; esac
done
sleep 0.5

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Hands" "$APP/Contents/MacOS/Hands"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
rsync -a --exclude '._*' --exclude xcuserdata --exclude project.yml "$ROOT/ios/HandsPhone" "$APP/Contents/Resources/"
if [ -n "${HANDS_BUNDLE_ID:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $HANDS_BUNDLE_ID" "$APP/Contents/Info.plist"
fi
xattr -cr "$APP"
codesign --force --options runtime --entitlements "$ROOT/Resources/Hands.entitlements" --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
# Install `hands` CLI symlink on PATH so any agent (Muse, Grok Bot, scripts, etc.) can call Hands.
for BIN_TARGET in "$HOME/.local/bin" "/opt/homebrew/bin"; do
  if [ -d "$BIN_TARGET" ] && [ -w "$BIN_TARGET" ]; then
    ln -sf "$APP/Contents/MacOS/Hands" "$BIN_TARGET/hands"
  fi
done
echo "Installed $APP"
