#!/usr/bin/env python3
"""Times Hands on 10 small Mac tasks and 3 iPhone tasks, and checks each result.

  python3 bench/run.py [--runs 5] [--phone "Simulator name"] [--no-mac]

Works in the background on Calculator and on scratch TextEdit files of its own. No model is involved: this
measures Hands' tools, not an assistant. "All passed" counts a task only if every run of it passed.
The phone tasks expect a simulator (they change Reduce Motion and put it back), never your own iPhone."""
import argparse, json, re, shutil, statistics, subprocess, tempfile, time
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument("--runs", type=int, default=5); ap.add_argument("--phone"); ap.add_argument("--no-mac", action="store_true")
opt = ap.parse_args()

def hands(*a):
    r = subprocess.run(["hands", *a, "--json", "--agent", "bench"], capture_output=True, text=True)
    j = json.loads(r.stdout or "{}")
    return j.get("text", ""), j.get("error")

def act(target, steps): return hands("act", *target, json.dumps(steps))

def ids(text): return {m[2]: int(m[1]) for m in re.finditer(r'^(\d+) \w+ "([^"]*)"', text, re.M)}

CALC = ["--app", "Calculator"]
def calc(keys, want):
    def go():
        e = ids(hands("look", *CALC)[0])
        text, err = act(CALC, [{"type": "click", "element": e[k]} for k in ["All Clear" if "All Clear" in e else "Clear"] + keys])
        return not err and f'Edit field: {want}"' in re.sub("[\u200e\u200f,]", "", text)
    return go

tmp = Path(tempfile.mkdtemp(prefix="hands-bench-")); n = 0
def doc(start, steps, check, close=True):
    """Opens a scratch file in TextEdit in the background, runs the steps, checks the window, closes it."""
    def go():
        global n; n += 1
        f = tmp / f"hands-bench-{n}.txt"; f.write_text(start)
        subprocess.run(["open", "-g", "-a", "TextEdit", f]); t = []
        for _ in range(40):
            t = re.findall(rf'^(\d+) TextEdit "{f.stem}', hands("windows")[0], re.M)
            if t: break
            time.sleep(0.1)
        if not t: return False
        w = ["--window", t[0]]
        area = re.search(r"^(\d+) TextArea", hands("look", *w)[0], re.M)
        ok = bool(area) and check(*act(w, [{**s, "element": int(area[1])} if s.get("element") == "text" else s for s in steps]), t[0], f)
        subprocess.run(["osascript", "-e", f'tell application "TextEdit" to close (every document whose name starts with "{f.stem}.") saving yes'], capture_output=True)
        return ok
    return go

def value(win):
    s = subprocess.run(["osascript", "-e", f'tell application "TextEdit" to get text of (first window whose id is {win})\'s document'], capture_output=True, text=True)
    return s.stdout.rstrip("\n")
def reads(want): return lambda text, err, win, f: not err and value(win) == want

mac = [
    ("Calculator: 47 × 12", calc(["4", "7", "Multiply", "1", "2", "Equals"], "564")),
    ("Calculator: 90 − 35", calc(["9", "0", "Subtract", "3", "5", "Equals"], "55")),
    # Calculator gives decimals to accessibility the way it would say them.
    ("Calculator: 8 ÷ 5", calc(["8", "Divide", "5", "Equals"], "one point six")),
    ("Calculator: 6 + 7 + 8", calc(["6", "Add", "7", "Add", "8", "Equals"], "21")),
    ("TextEdit: type into an empty file", doc("", [{"type": "type", "element": "text", "text": "hello from hands"}], reads("hello from hands"))),
    ("TextEdit: replace everything", doc("old words", [{"type": "set_value", "element": "text", "text": "new words"}], reads("new words"))),
    ("TextEdit: change one word", doc("the quick fox", [{"type": "select", "element": "text", "text": "quick"}, {"type": "type", "element": "text", "text": "slow"}], reads("the slow fox"))),
    ("TextEdit: two lines", doc("", [{"type": "type", "element": "text", "text": "one\ntwo"}], reads("one\ntwo"))),
    ("Finder: list windows without errors", lambda: hands("windows")[1] is None),
    ("Refuses an app that isn't open", lambda: bool(act(["--app", "No Such App"], [{"type": "click", "x": 9, "y": 9}])[1])),
]

def phone(steps, want):
    def go():
        text, err = hands("phone", "--device", opt.phone, json.dumps(steps))
        return want in (err or text)
    return go
SET = {"type": "open", "app": "com.apple.Preferences", "restart": True}
MOTION = [SET, {"type": "tap", "label": "Accessibility"}, {"type": "tap", "label": "Motion"}]
phones = [
    ("iPhone: turn Reduce Motion on and off", phone(MOTION + [{"type": "set", "label": "Reduce Motion", "on": True}, {"type": "set", "label": "Reduce Motion", "on": False}], "now off (read back: 0)")),
    ("iPhone: scroll to a row off screen", phone([SET, {"type": "scroll_to", "label": "Developer"}], '"Developer" is on screen')),
    ("iPhone: stop when a check fails", phone([SET, {"type": "expect", "label": "No such row", "seconds": 0.3}, {"type": "home"}], "Step 2 of 3 failed")),
]

todo = ([] if opt.no_mac else mac) + (phones if opt.phone else [])
if not opt.no_mac: hands("open-app", "Calculator")
if opt.phone: hands("phone", "--device", opt.phone, json.dumps([SET]))   # start the runner outside the timings
print(f"| Task | Passed | Median |\n|---|---|---|"); full = 0
for name, go in todo:
    ok, took = 0, []
    for _ in range(opt.runs):
        t = time.time()
        try: ok += bool(go())
        except (KeyError, AttributeError, ValueError): pass
        took.append(time.time() - t)
    full += ok == opt.runs
    print(f"| {name} | {ok}/{opt.runs} | {statistics.median(took):.1f} s |", flush=True)
print(f"\nAll passed: {full} of {len(todo)} tasks passed every one of {opt.runs} runs.")
shutil.rmtree(tmp)
