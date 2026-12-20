# Demo films

## `film.html`: the 31-second launch film

It uses the shipped pointer: the same rounded outline and corner radii as `PointerShape`, and the same badge and card placement. It also uses the app's motion model: a slight arc, Fitts-style timing, minimum-jerk easing and a small lean. Agent badges are the real marks Hands draws, exported from the app:

```bash
~/Applications/Hands.app/Contents/MacOS/Hands --marks marks --clear --size 512
node render.js . film.html hands-film.mp4 31 1920 1080 30
node render.js . film.html --snap 31 1920 1080 30 0 9.3 13.2 18.2 24.8 29.5   # stills to check
```

Beats: hero, into the Mac, ask (⌘⌥), two agents (Claude in Safari, Codex in Calendar), show me (ring and arrow), Claude Code through MCP (asks before booking), and the end card. Pointer paths and card text are pure functions of time. Everything else is one paused GSAP timeline.

Sound: `sound.py` synthesizes the score from the same timings, in plain Python with no dependencies, and comes out the same on every run. It has clicks, keys and scroll ticks placed where they happen on screen, panned to each agent's window. It also has whooshes on camera moves, bubble pops, chimes, the pen and a quiet pad that resolves on the end card. It comes out at about -17.5 LUFS with a -1.8 dBFS peak.

```bash
python3 sound.py score.wav
ffmpeg -i hands-film.mp4 -i score.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 192k -shortest hands-film-sound.mp4
```

## `film2.html`: the 14-second launch cut

A fast brand cut at 120 bpm, built on the same pointer shape and motion model: arrowhead mask wipes, ⌘⌥ slam over yellow step blocks, agents working around the keys while your arrow stays put, windows over a sky with a word swap, a pill marquee of real actions, Claude Code cards, and the agents' marks chaining into the Hands mark. `SUB=6` renders six samples across a 180° shutter per frame for motion blur.

```bash
SUB=6 node render.js . film2.html hands-launch.mp4 14 1920 1080 30
python3 sound2.py score2.wav
ffmpeg -i hands-launch.mp4 -i score2.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 192k -shortest hands-launch-sound.mp4
```

## `film4.html`: talk over it, any agent (15.5 s, dark)
The premium cut, set on a dark stage with real-scale UI, depth of field and a slow camera. You ask for Lucia's at 7. Claude picks 7:00 and starts typing a note, and you talk over it with "no, make it 8.". When you let go, its pointer stops. It switches to 8:00, asks before reserving, and adds the booking to Calendar after your "yes". Then five assistants connected over MCP work at once, each with its own pointer, until esc, esc stops them. Every on-screen state follows what the app does; the film's own captions are the big words, "Planning while you talk" and "Any agent."

`sound4.py` mixes the score from Epidemic Sound recordings: *Theories* by Out To The World, plus recorded mouse and key sounds and designed whooshes and hits. They aren't in the repo; the file lists what to download into `audio/es/`.
```bash
FRAMEDIR=.frames SUB=3 nice -n 19 node render.js . film4.html hands-anyagent.mp4 15.5 1920 1080 30
python3 sound4.py score4.wav
ffmpeg -i hands-anyagent.mp4 -i score4.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 256k -shortest hands-anyagent-sound.mp4
```

## `film3.html`: talk over it (15 s)
Shows talking over a working agent. You ask for Lucia's at 7. Claude picks 7:00 and heads for Reserve. You say "no, make it 8", the beat drops out and your words land as hits, and the pointer stops. It changes course, books 8:00 and adds it to Calendar. Then three agents are working, you press esc twice, and they all stop. `sound3.py` scores it on the same 120 bpm grid.
```bash
SUB=6 node render.js . film3.html hands-talk.mp4 15 1920 1080 30
python3 sound3.py score3.wav
ffmpeg -i hands-talk.mp4 -i score3.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 192k -shortest hands-talk-sound.mp4
```

## `demo.html`: the first 31-second film

`demo.html` is the whole 31-second film. Its motion is one paused [GSAP](https://gsap.com) timeline: `window.render(t)` seeks it to `t`, then paints the few things that are pure functions of time (typing, the waveform, the calculator display). GSAP's own clock is switched off and nothing is random, so any frame can be rendered on its own and always comes out the same.

Beats are timeline labels: `intro`, `toDesk`, `ask`, `split`, `work`, `show`, `code`, `outro`.

```bash
npm install
npm run render                                                     # hands-demo.mp4
node render.js . demo.html --snap 31 1920 1080 30 5.5 11.2 19.9   # stills to check
```

`render.js` renders with Chromium's software rasterizer and fixed colour and font settings, so the same `t` gives byte-identical frames between runs. It uses Playwright's browser, or any Chromium in the Playwright cache, or `CHROMIUM=<path>`.

## film5: the brand cut (15.5 s)

`film5.html` tells the film4 story in a brand-led look: a MacBook opening, ⌘⌥ keycaps with the ask, close-ups of the screen while Claude books Lucia's behind your Notes, "no, make it 8." as kinetic type, "Talk over it.", four agents each on its own desktop, two esc keys on an orange card, then the lockup. The score is `sound5.py` (same licensed audio as film4, not in the repo).

    python3 sound5.py score5.wav
    mkdir -p .frames && FRAMEDIR=.frames SUB=3 nice -n 19 node render.js . film5.html hands-brand.mp4 15.5 1920 1080 30
    ffmpeg -i hands-brand.mp4 -i score5.wav -map 0:v -map 1:a -c:v copy -c:a aac -b:a 256k -shortest hands-brand-sound.mp4

## `devapp/`: the developer promo (`hands-devs.mp4`, 28 s)
These are real agents on a real desktop, not a code-rendered film. Codex and Claude Code each drive their own app through Hands at the same time, while Xcode and Chrome stay in the background.

- **Codex in Xcode:** it presses Run on `ios/Packlist`, which ships with a planted `isDone` compile error. It reads the error, fixes the file and runs the app again until Xcode says it's running.
- **Claude Code in Chrome:** it tests `web/index.html`, served with `python3 -m http.server 5173`. The signup form's email check rejects `+` addresses. Claude fills the form, hits the error, circles it with `hands_draw` and explains it with `hands_say`.

Setup:
- `xcodegen generate` in `ios/`.
- Make a simulator named "Hands Demo iPhone" and set it as Xcode's run destination: `set active run destination` from AppleScript, so the device menu never appears on camera.
- Open Chrome with a clean `--user-data-dir` so no bookmarks show.

Record with `Hands --record <dir> --apps "Xcode,Google Chrome" --desktop --fps 24`. The cut script is `promo_cut.sh` in the evidence workspace. Reset `ContentView.swift` to `isDone` before each take.

## `film6.html`: the developer launch film (`hands-devs-film.mp4`, 42 s)
A designed film built around three real takes; no screen is mocked.
- **Codex in Xcode:** fixes the build.
- **Claude Code in Chrome:** finds the signup bug.
- **Claude Code on the iPhone simulator:** taps through Packlist and confirms the counter, using Hands' new simulator taps.

The takes play as planes on a pale field with a dot grid and graphite hairlines. Hands' pointer opens and closes the film, and one circle carries each cut: Claude's drawn circle becomes the ring on Xcode's error marker, which becomes the iPhone's first checkbox.

Frames come from the recordings, cropped per window into `.frames/f6/` (ignored by git). Render it with `SUB=3 node render.js . film6.html out.mp4 41.8 1920 1080 30`. The iPhone take was recorded with `--apps "Device Hub" --titles "Hands Demo"` so that only the demo simulator window is captured.

## `film7.html`: the crafted launch film (`hands-devs-launch.mp4`, 42 s)

A three.js film in lit 3D: paper, marble, charcoal and stone materials drawn in code, a cut-paper collage, and the Hands pointer as a solid object. The three real agent takes (Claude in Chrome, Codex in Xcode, Claude on the iPhone simulator) play on cards lying in the scene. A large pointer sweeps through the lens to carry each cut.

Shots: pointer over collage, Chrome take, marble slabs, Xcode take, radial composition of all three takes, a tunnel down to one dot, iPhone take, and the pointer alone with Claude's ring drawn around it.

It reads the same `.frames/f6/` sequences as film6. Render with software WebGL: `WEBGL=1 SUB=2 node render.js . film7.html out.mp4 42.4 1920 1080 30`.
