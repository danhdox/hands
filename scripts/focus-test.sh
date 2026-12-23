#!/bin/bash
# Checks that what the user types while Hands borrows the front app reaches their own app (Hands --focus-test).
# Opens two scratch windows and takes keyboard focus for about 20 seconds, so it first waits (up to
# WAIT seconds, default 600) until the Mac has been left alone for a minute.
set -euo pipefail
HANDS="${1:-$HOME/Applications/Hands.app/Contents/MacOS/Hands}"
DIR="$(mktemp -d)"
cleanup() { pkill -f "$DIR/" || true; rm -rf "$DIR"; }
trap cleanup EXIT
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
until [ "$("$DIR/idle")" -ge 60 ]; do [ $SECONDS -lt $END ] || { echo "SKIP: the Mac is in use; nothing was tested."; exit 3; }; sleep 2; done
open -g "$DIR/user.app"; open -g "$DIR/target.app"; sleep 1.5
OK=0; "$HANDS" -pointerIdleSeconds 1 --focus-test hands.focustest.user hands.focustest.target 2>"$DIR/log" || OK=1
sleep 0.5
python3 - "$DIR/user.app.txt" "$DIR/target.app.txt" <<'PY' || OK=1
import sys
user, target = (open(p).read() for p in sys.argv[1:])
az = "abcdefghijklmnopqrstuvwyz"
want = "".join(az[(i + r) % 25] for r in (0, 1) for i in range(200))
print("PASS" if user == want else "FAIL", f"the user's window has {len(user)} of 400 letters, {'in order' if user == want else 'NOT as typed: ' + user}")
leak = target.replace("X", "")
print("PASS" if not leak else "FAIL", f"the other window has {len(target)} letters from Hands and {len(leak)} of the user's")
sys.exit(user != want or bool(leak))
PY
[ $OK = 0 ] || { echo "  first keys the user's window saw: $(cut -c1-60 "$DIR/user.app.txt.keys")"; }
grep "Hands:" "$DIR/log" | sed 's/.*Hands: /  /' || true
exit $OK
