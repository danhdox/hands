#!/bin/bash
# Checks that what the user types while Hands borrows the front app reaches their own app (Hands --focus-test).
# Opens two scratch windows and takes keyboard focus for about 20 seconds, so it first waits (up to
# WAIT seconds, default 600) until the Mac has been left alone for two minutes.
set -euo pipefail
HANDS="${1:-$HOME/Applications/Hands.app/Contents/MacOS/Hands}"
DIR="$(mktemp -d)"
FRONT=""; HP=""; WD=""
# On any exit or signal: stop the test and its two windows, and put the app that was in front back there.
cleanup() {
  trap - EXIT INT TERM HUP
  [ -z "$WD" ] || kill "$WD" 2>/dev/null || true
  [ -z "$HP" ] || kill -9 "$HP" 2>/dev/null || true
  pkill -f "$DIR/" || true
  [ -z "$FRONT" ] || open -b "$FRONT" 2>/dev/null || true
  rm -rf "$DIR"
}
trap cleanup EXIT; trap 'exit 130' INT TERM HUP
cat > "$DIR/w.swift" <<'SWIFT'
import AppKit
final class D: NSObject, NSApplicationDelegate, NSTextViewDelegate {
    let out = Bundle.main.bundlePath + ".txt"; var w: NSWindow!; var log = ""
    func applicationDidFinishLaunching(_ n: Notification) {
        w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let t = NSTextView(frame: w.contentView!.bounds); t.isAutomaticTextReplacementEnabled = false; t.isAutomaticSpellingCorrectionEnabled = false
        t.delegate = self; w.contentView!.addSubview(t); w.title = "Hands focus test"; w.makeFirstResponder(t); w.makeKeyAndOrderFront(nil)
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { e in
            self.log += (e.characters ?? "") + (e.type == .keyDown ? "↓" : "↑") + (e.isARepeat ? "R " : " ")
            try? self.log.write(toFile: self.out + ".keys", atomically: true, encoding: .utf8); return e
        }
        try? "".write(toFile: out, atomically: true, encoding: .utf8)
    }
    func textDidChange(_ n: Notification) { try? (n.object as! NSTextView).string.write(toFile: out, atomically: true, encoding: .utf8) }
}
let d = D(); NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.delegate = d; NSApplication.shared.run()
SWIFT
cat > "$DIR/idle.swift" <<'SWIFT'
import CoreGraphics
print(Int([CGEventType.mouseMoved, .leftMouseDown, .keyDown, .scrollWheel].map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min()!))
SWIFT
swiftc -o "$DIR/w" "$DIR/w.swift"; swiftc -o "$DIR/idle" "$DIR/idle.swift"
for N in user target; do
  A="$DIR/$N.app"; mkdir -p "$A/Contents/MacOS"; cp "$DIR/w" "$A/Contents/MacOS/$N"
  plutil -create xml1 "$A/Contents/Info.plist"
  for KV in "CFBundleIdentifier hands.focustest.$N" "CFBundleExecutable $N" "CFBundleName $N" "CFBundlePackageType APPL"; do plutil -insert "${KV% *}" -string "${KV#* }" "$A/Contents/Info.plist"; done
  codesign --force --sign - "$A" 2>/dev/null
done
if [ -n "${HOLD_ONLY:-}" ]; then   # the holding part alone: doesn't take focus, needs only a 3-second pause
  open -g "$DIR/user.app"; sleep 1.5; OK=1
  for _ in $(seq 40); do R="$("$HANDS" --hold-test hands.focustest.user 2>/dev/null)" && OK=0; case "$R" in SKIP*) sleep 1 ;; *) break ;; esac; done
  echo "$R"; sleep 0.5; GOT="$(tr -cd a-z < "$DIR/user.app.txt")"   # drops the test's own F20
  [ "$GOT" = abcdefghijklmnopqrstuvwyzabcdefghijklmnopqrstuvwyz ] && echo "PASS all 50 letters arrived in order" || { echo "FAIL arrived: $GOT"; OK=1; }
  exit $OK
fi
END=$((SECONDS + ${WAIT:-600}))
until [ "$("$DIR/idle")" -ge 120 ]; do [ $SECONDS -lt $END ] || { echo "SKIP: the Mac is in use; nothing was tested."; exit 3; }; sleep 2; done
FRONT="$(lsappinfo info -only bundleid "$(lsappinfo front)" 2>/dev/null | sed -n 's/.*="\(.*\)"/\1/p')"
open -g "$DIR/user.app"; open -g "$DIR/target.app"; sleep 1.5
# STRESS=n repeats the riskiest moment (typing starts as the other window comes in front) n times instead.
# KEEP=dir keeps what each window received, and Hands' trace of the faked keys, for a failed run.
export HANDS_TEST_TRACE="$DIR/trace"
# The test stops itself after 45 seconds, or at once when the real user touches the Mac; it is killed here at 60 whatever happens.
"$HANDS" -pointerIdleSeconds 1 ${STRESS:+--focus-stress "$STRESS"} --focus-test hands.focustest.user hands.focustest.target 2>"$DIR/log" & HP=$!
( sleep 60; kill -9 $HP 2>/dev/null ) & WD=$!
OK=0; RC=0; wait $HP || RC=$?
kill $WD 2>/dev/null || true; WD=""; HP=""
[ $RC != 3 ] || { FRONT=""; echo "SKIP: the user came back, so the test stopped; nothing was tested."; exit 3; }   # it has already put their app back
[ $RC = 0 ] || OK=1
[ $RC -lt 128 ] || echo "FAIL the test was killed (it ran past 60 seconds, or was stopped from outside)"
sleep 0.5
python3 - "$DIR/user.app.txt" "$DIR/target.app.txt" "${STRESS:-0}" <<'PY' || OK=1
import sys
user, target = (open(p).read() for p in sys.argv[1:3])
az = "abcdefghijklmnopqrstuvwyz"
want = "".join(az[(i + r) % 25] for r in (0, 1) for i in range(200))
if int(sys.argv[3]): want = "".join(az[(i + r) % 25] for r in range(int(sys.argv[3])) for i in range(16))
print("PASS" if user == want else "FAIL", f"the user's window has {len(user)} of {len(want)} letters, {'in order' if user == want else 'NOT as typed: ' + user}")
leak = target.replace("X", "")
print("PASS" if not leak else "FAIL", f"the other window has {len(target)} letters from Hands and {len(leak)} of the user's")
sys.exit(user != want or bool(leak))
PY
[ $OK = 0 ] || { echo "  first keys the user's window saw: $(cut -c1-60 "$DIR/user.app.txt.keys")"; }
if [ $OK != 0 ] && [ -n "${KEEP:-}" ]; then mkdir -p "$KEEP"; cp "$DIR"/trace "$DIR"/log "$DIR"/*.txt "$DIR"/*.keys "$KEEP"/ 2>/dev/null || true; fi
grep "Hands:" "$DIR/log" | sed 's/.*Hands: /  /' || true
exit $OK
