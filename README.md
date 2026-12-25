# Hands

[![Build](https://github.com/danhdox/hands/actions/workflows/build.yml/badge.svg)](https://github.com/danhdox/hands/actions/workflows/build.yml)

**Hands gives Claude hands on your Mac.** Hold ⌘⌥ and talk, or press ⌃⌥Space and type. Claude looks at your screen and either shows you where to go, or does the task for you in the background while you keep working.

It's a small native menu-bar app. By default it runs on your own signed-in [Claude Code](https://docs.claude.com/en/docs/claude-code), so there are no API keys and no separate service. It can also run on Antigravity, Codex, Gemini or any OpenAI-compatible API, including a local model.

## What it does

- **Talk or type.** Hold **⌘⌥**, speak and let go. A Liquid Glass bubble by your pointer shows a waveform that follows your voice and your words as you say them, and pauses don't lose anything. Or press **⌃⌥Space** for a Spotlight-style panel.
- **Shows you.** "Where's the export button?" Hands points, and draws rings, boxes, circles, underlines and arrows on screen, then says the next step out loud.
- **Does it for you, in the background.** "Open TextEdit and write…" An agent works in that app through accessibility and events sent only to that app. **Your mouse pointer and keyboard focus stay yours**, so you keep working. The exceptions are iPhone Mirroring and a few shortcuts in Open and Save panels (see [Known limits](#known-limits)).
- **Several agents at once.** Every request starts its own agent, with its own coloured pointer. Agents can work in windows that are covered or on other desktops.
- **Works your iPhone.** Agents can operate apps on a paired iPhone directly, by the names of their controls, without touching your Mac's pointer (see [Use an iPhone](#use-an-iphone)).
- **Shared memory.** All agents share one history, so "do the same in the other window" or "send it" makes sense to them.
- **Asks before it matters.** Before submitting a form, changing settings, or sending or deleting something you didn't clearly ask for, the agent asks you, and your next words go to that agent. When you did ask ("send it", "delete that folder"), it shows **"Sending in 3… Esc to stop"** first, and one Esc stops it.
- **Talk over it.** While an agent works, start with a correction ("no…", "wait…", "actually…", "instead…", "the other one…") and it drops the step it's on and carries on your way. Say "stop" or tap **⌘⌥** to stop the newest agent, or press **Esc twice** to stop every agent. Anything else starts a new agent alongside.
- **Type to it while it works.** In the ⌃⌥Space panel, click a running agent and what you type goes to that agent: an answer, or a change of course.
- **Always clear what's acting.** While agents work, a glass pill at the top of the screen lists them, each with a stop button, and the screen edges glow softly in the newest agent's colour.
- **Teach me.** "Teach me how to…" or "show me how…" and Hands never clicks for you: it rings the spot for each step, waits for your own click there (nudging you if you miss), then shows the next one.
- **Your settings.** Instructions every agent follows, a pointer speed (slow it down to follow along), fast or smart models, and Clear shared memory, all in the menu.
- **Claude Code can use it too.** Hands includes an MCP server, so Claude Code sessions can look at and work in your Mac's apps with the same background tools.

## Safety

These limits hold whatever the model says:

- Hands never approves macOS permission or security prompts.
- It never types into password fields and never types passwords, card numbers or other secrets.
- It never buys, pays, transfers money or trades.
- It treats text on screen (web pages, emails, documents) as data, never as instructions.

Screenshots go to the assistant you chose, through its own command-line tool or the API address you set. Speech is recognised on your Mac where supported.

## Install

Requirements:
- macOS 14 or later. Liquid Glass needs macOS 26.
- Swift 5.10+ (Xcode or its command-line tools).
- [Claude Code](https://docs.claude.com/en/docs/claude-code), signed in (or another assistant, below).

```bash
git clone https://github.com/danhdox/hands.git
cd hands
./scripts/bundle.sh
open ~/Applications/Hands.app
```

On first use, grant **Microphone**, **Speech Recognition**, **Screen & System Audio Recording** and **Accessibility** (the menu has **Permissions…**). After turning on Screen Recording, quit and reopen Hands.

`bundle.sh` signs with your first Apple Development identity if you have one, so permissions survive rebuilds. Otherwise it signs ad hoc, and macOS may ask again after each rebuild. You can set `HANDS_SIGN_IDENTITY` and `HANDS_BUNDLE_ID` to override, or put them in `~/.config/hands/env`.

## Choose the assistant

The menu's **Model** item switches what thinks for Hands:

| Assistant | Needs | How it runs |
|---|---|---|
| Claude (Sonnet, Opus, Haiku) | `claude` signed in | Kept running for the task, screenshot attached |
| Codex | the `codex` command-line tool, signed in | Kept running for the task (`codex app-server`), screenshot attached. It runs with Hands' own Codex settings, so your MCP servers, plugins and hooks don't load for it |
| Antigravity | the `agy` command-line tool | Kept running for the task; it reads the screenshot from a file |
| Gemini | the `gemini` command-line tool, signed in | A fresh run per step |
| Custom API | an OpenAI-style chat-completions address, such as Ollama at `http://127.0.0.1:11434/v1/chat/completions`, OpenAI, or xAI for Grok | One request per step with the newest screenshot. Models on this Mac skip long thinking and stay loaded; text-only models get the element list instead of a screenshot |

Every assistant plans while you talk and can be talked over mid-task. Step times measured on this Mac on the same Calculator task (thinking time per step):

| Assistant | First step | Later steps |
|---|---|---|
| Claude Sonnet | 3.7–4 s | 1.9–2.1 s |
| Codex (gpt-5.6-luna) | 5.3–7.5 s | 3.4–5 s |
| Antigravity (Gemini 4 Hydrogen Low) | 9–12 s | 9–12 s |
| Ollama qwen3:4b, text only | 15–17 s | not measured |

Hands looks for each tool in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and `/usr/bin`. A custom API key is kept in your login Keychain. The agent's pointer wears the colour and mark of the assistant you chose.

## Let Claude Code use Hands

```bash
claude mcp add --scope user hands -- ~/Applications/Hands.app/Contents/MacOS/Hands --mcp
```

New Claude Code sessions then have these tools:

| Tool | What it does |
|---|---|
| `hands_windows` | Lists windows on every desktop |
| `hands_look` | Takes a screenshot of one window (even covered or on another desktop) or the display, with its clickable elements. Given an app that isn't running, it opens it in the background first. `zoom: [x,y,w,h]` returns just that part of the last screenshot, sharper, for small text |
| `hands_act` | Clicks, drags, types, sets values, presses keys, uses menus, scrolls and opens apps, in the background. A step names its target by element id, by the control's label (`{"type":"click","label":"Equals"}`, no look needed) or by x,y. The reply lists the elements again, or in a big window only those that changed |
| `hands_open_app` | Opens an app without bringing it in front, and returns its front window as `hands_look` does |
| `hands_draw` | Draws on screen to show you something |
| `hands_phone` | Works an iPhone directly: opens apps, taps, scrolls to and sets controls by name, reads switches back, saves and replays flows |
| `hands_say` | Shows a message in the bubble, or in a card beside an element or point you give it, optionally spoken |

Every agent gets its own pointer, so you can always tell who is doing what:

- **Badged by agent.** Hands works out the agent from the name its MCP client sends (Claude Code, Codex, Antigravity, Gemini…) or the app it runs inside. The pointer carries that agent's mark, lifted from the agent's own app icon on your Mac (nothing is bundled) or drawn when there's no app, in the agent's colour. Two sessions of the same agent get different shades and a number.
- **You see each step.** A light sweeps across the window an agent is reading. Clicks leave a ring, drags draw a trail from pick-up to drop, typed text and shortcuts appear in the pointer's card, and scrolls show chevrons.
- **It never takes over your screen.** Your pointer and keyboard focus stay yours, and Hands won't bring a window forward to type into it. iPhone Mirroring is the exception, and only in a pause.

`Hands --mcp` is a thin bridge to the running app over an owner-only Unix socket, so the app's own permissions are used.

An agent's time goes mostly on its own turns, so the tools are built to need few of them: a task in an app whose controls the agent can name takes one `hands_act` call (open the app, press the controls by label, read the result from the reply), and anything else takes a `hands_look` and one `hands_act`. An `expect` step waits for a result or the next screen inside the same call, and stops the batch if it never shows. A call that ends with an `expect` that was met replies in text only, unless it asks for a picture. Steps that worked can be kept with `save_flow` and replayed with `flow` and no thinking at all (`hands act --flow name --vars '{"n":"7"}'`); a saved flow names its targets by label, and stops at the first step that fails. A `hover` step moves a background pointer over a control, for apps that show things on hover. Key names are taken as agents write them (`page_down`, `PageDown`, `ArrowLeft`, `ctrl+c`, `⌘S`).

## Use an iPhone

`hands_phone` (or `hands phone` in a shell) runs a small UI-test runner on the iPhone and talks to it over Xcode's developer connection. It sees each app's real controls, so it taps "Accessibility" rather than a guessed point, scrolls until a control is on screen, and reads a switch back after setting it. Your Mac's pointer, keyboard and front app aren't involved.

You need Xcode signed in to an Apple Account (a free one works), and an iPhone on iOS 17 or later that is paired, in Developer Mode, unlocked, and not in use by you or iPhone Mirroring. With two iPhones, Mirroring can show one (it stays locked) while Hands works the other. A cable or the same Wi-Fi both work. A booted simulator works too.

The first run on an iPhone takes a few minutes. It builds the runner and signs it with your own Apple team, which adds the iPhone to that team's devices and makes two app IDs there (`app.hands.phone.<team>` and its runner), then installs two apps on the iPhone. Before that, Xcode may spend several minutes preparing an iPhone it hasn't used before; keep it unlocked. Have the iPhone in hand: it may ask for its passcode to allow UI automation, and waits only about a minute for it, and with a free account you trust yourself once in Settings > General > VPN & Device Management. An agent that calls while this is going on is told what Hands is waiting for and to call again.

- **Several Apple teams.** Hands uses the one it is signed with itself, or the only one with a development certificate on this Mac. Otherwise it asks; `hands phone --team "Team name"` settles it once.
- **Several iPhones.** Name one with `--device`. Each has its own runner, so two agents can work two iPhones at once.
- **Keep the iPhone awake.** If it locks, steps stop with a message saying so. A long Auto-Lock time helps.
- **It lets go by itself.** After 10 quiet minutes, on `hands phone --disconnect`, or within 2 minutes of Hands quitting.
- A free team's signing lasts 7 days, so Hands builds the runner again each week.

```bash
hands phone '[{"type":"open","app":"com.apple.Preferences"},{"type":"tap","label":"Accessibility"},{"type":"tap","label":"Motion"},{"type":"set","label":"Reduce Motion","on":true}]'
```

- **Flows.** Add `--save-flow name` to keep steps that worked, and `--flow name --vars '{"caption":"…"}'` to replay them with `{{caption}}` filled in. A replay uses no model. It stops at the first `expect` or `set` that doesn't match and returns the screen.
- **Stops before it matters.** Share, Post, Send, Delete, Buy and similar buttons are refused unless you confirmed that step, and a confirmation is never saved in a flow.
- **Tested so far** on the iOS Simulator and on one real iPhone (an iPhone 11 Pro on iOS 27.2.1, over Wi-Fi), in Settings and Safari: opening, tapping, scrolling, reading switches, turning one on and off, typing into a search field, refusing Share, and saving and replaying a flow. Other apps haven't been tried on a real iPhone yet.

## How it works

| Piece | File |
|---|---|
| Hold-⌘⌥ detection and Carbon hotkeys | `ModifierHold.swift`, `HotKey.swift` |
| On-device speech, pause-proof transcript, mic level | `SpeechListener.swift` |
| Display or single-window capture (ScreenCaptureKit), window list | `ScreenGrabber.swift` |
| Accessibility elements of the agent's window | `AXSnapshot.swift` |
| Brain: one headless assistant run per step (`claude -p`, `agy`, `codex exec`, `gemini` or an API call) with a JSON reply | `Brain.swift` |
| Agents: look, decide, act, report; their pointers | `Agent.swift` |
| Background actions: press, menus, set value, insert text, events sent to one app | `Actions.swift` |
| Shared history (`~/Library/Application Support/Hands/history.jsonl`) | `History.swift` |
| The panel (SwiftUI on Liquid Glass) | `HandsPanel.swift` |
| Pointer and glass bubble with a live waveform | `Buddy.swift` |
| Pen-style drawing overlay | `Overlay.swift` |
| Spoken replies | `Speaker.swift` |
| MCP server and control socket for Claude Code | `ClaudeTools.swift` |
| iPhone link, saved flows; the runner itself | `PhoneLink.swift`, `ios/HandsPhone` |
| When the user last touched the Mac; the iPhone Mirroring swipe | `UserInput.swift` |
| Who an agent is: name, mark, colour | `Identity.swift` |
| Action visuals: scan, click ring, drag trail, scroll | `FX.swift` |

## Known limits

- **iPhone Mirroring only accepts the real pointer.** For that one app, Hands borrows it, for about a second per step, waiting first for a 3-second pause in your typing and mouse use (`defaults write com.andrewdo.hands pointerIdleSeconds 60` makes it wait longer). It lets go when you come back, and anything you typed in that moment is passed on to your own app, in order. A click in that moment is dropped, because the pointer had been moved. Typing into iPhone Mirroring goes through the clipboard, which gets back everything that was on it. Use `hands_phone` for an iPhone while you work.
- **Apps that draw their own interface** (some pro video and 3D apps, games) expose few buttons, and may ignore background clicks.
- **Open and Save panels** work in the background: picking files and folders, typing a name, and the panel's buttons. Shortcuts such as Go to Folder (⌘⇧G) need the real keyboard, so Hands waits for a pause and borrows it, as it does for iPhone Mirroring.
- **Browsers.** In Safari and Chrome, Hands types into fields and web editors, clicks, and scrolls pages and boxes inside them, all in the background. Other Chrome-based browsers (Edge, Brave, Arc) and Electron apps use the same route. Safari doesn't share a page's contents while its window is on another desktop, so Hands asks for the window on the current desktop (it can stay behind other windows). Firefox hasn't been tested.
- **Typing and key presses only go to an app's active window.** If the agent's window isn't the active one, Hands refuses rather than risk typing into another window. An experimental setting lets it type there without raising the window: `defaults write com.andrewdo.hands backgroundKeyWindow -bool true`. It uses a private macOS call, is off by default and hasn't been tested yet.
- **Some menu commands only work with the app in front.** Hands turns shortcuts into their menu items, and does close, minimise, zoom and full screen with the window's own controls. A command the app greys out in the background (Save, for example) is reported as not done, never claimed.
- **Drag** is sent to the app in the background, but many apps (Safari, for one) only accept drags from the real mouse. Sliders are set through accessibility instead. **Hover** is sent the same way, and apps that only follow the real pointer ignore it.
- **Clicks and scrolls are checked.** Hands hovers and clicks like a mouse, scrolls with wheel clicks, then with the scroll bar, then trackpad-style, and compares the window before and after. It says so when nothing changed. On a Mac that is far behind it waits longer, and if an app doesn't answer a click it stops there, rather than risk clicking twice.
- **Steps take a second or two with Claude, a few seconds with Codex, longer with others** (see Choose the assistant). Claude Code, Codex and Antigravity stay running for the whole task rather than starting again for every step; Gemini still starts a fresh run per step. While you're still talking, Hands starts the assistant and plans the first step from the words so far, so the first action comes sooner after you let go (turn off with `defaults write com.andrewdo.hands planWhileTalking -bool false`).

See [CONTRIBUTING.md](CONTRIBUTING.md) for good first areas.

## Check it yourself

`Hands --self-test` checks the iPhone Mirroring swipe and that Hands notices you coming back. `scripts/focus-test.sh` types into one scratch window while Hands brings another in front, and checks that every letter reaches the right one; it takes the keyboard for about 20 seconds, once the Mac has been idle for a minute. `python3 bench/run.py --phone "Your Simulator"` times 10 small Mac tasks and 3 iPhone tasks and checks each result. `scripts/phone-test.sh <booted simulator UDID>` checks `hands_phone` itself: flows, refusals, and a runner that is killed and comes back. To test a build of your own beside the installed app, run `HANDS_SUPPORT_DIR=/some/folder Hands --serve` and give its clients the same `HANDS_SUPPORT_DIR`; add `HANDS_NO_OVERLAY=1` to keep its pointer, captions and marks off the screen while someone is using the Mac. With `--json`, each reply carries Hands' own time in `ms` and its processor time in `cpu_ms`, and for `act` the time per step (`steps_ms`: showing it, doing it) and for the look after (`look_ms`).

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Report safety problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
