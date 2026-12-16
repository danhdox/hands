# Hands

[![Build](https://github.com/danhdox/hands/actions/workflows/build.yml/badge.svg)](https://github.com/danhdox/hands/actions/workflows/build.yml)

**Hands gives Claude hands on your Mac.** Hold ⌘⌥ and talk, or press ⌃⌥Space and type. Claude looks at your screen and either shows you where to go, or does the task for you in the background while you keep working.

It's a small native menu-bar app. By default it runs on your own signed-in [Claude Code](https://docs.claude.com/en/docs/claude-code), so there are no API keys and no separate service. It can also run on Antigravity, Codex, Gemini or any OpenAI-compatible API, including a local model.

## What it does

- **Talk or type.** Hold **⌘⌥**, speak and let go. A Liquid Glass bubble by your pointer shows a waveform that follows your voice and your words as you say them, and pauses don't lose anything. Or press **⌃⌥Space** for a Spotlight-style panel.
- **Shows you.** "Where's the export button?" Hands points, and draws rings, boxes, circles, underlines and arrows on screen, then says the next step out loud.
- **Does it for you, in the background.** "Open TextEdit and write…" An agent works in that app through accessibility and events sent only to that app. **Your mouse pointer and keyboard focus are never moved**, so you keep working.
- **Several agents at once.** Every request starts its own agent, with its own coloured pointer. Agents can work in windows that are covered or on other desktops.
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
| `hands_look` | Takes a screenshot of one window (even covered or on another desktop) or the display, with its clickable elements |
| `hands_act` | Clicks, drags, types, sets values, presses keys, uses menus, scrolls and opens apps, in the background |
| `hands_open_app` | Opens an app without bringing it in front |
| `hands_draw` | Draws on screen to show you something |
| `hands_say` | Shows a message in the bubble, or in a card beside an element or point you give it, optionally spoken |

Every agent gets its own pointer, so you can always tell who is doing what:

- **Badged by agent.** Hands works out the agent from the name its MCP client sends (Claude Code, Codex, Antigravity, Gemini…) or the app it runs inside. The pointer carries that agent's mark, lifted from the agent's own app icon on your Mac (nothing is bundled) or drawn when there's no app, in the agent's colour. Two sessions of the same agent get different shades and a number.
- **You see each step.** A light sweeps across the window an agent is reading. Clicks leave a ring, drags draw a trail from pick-up to drop, typed text and shortcuts appear in the pointer's card, and scrolls show chevrons.
- **It never takes over your screen.** Your pointer and keyboard focus stay yours, and Hands won't bring a window forward to type into it.

`Hands --mcp` is a thin bridge to the running app over an owner-only Unix socket, so the app's own permissions are used.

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
| Who an agent is: name, mark, colour | `Identity.swift` |
| Action visuals: scan, click ring, drag trail, scroll | `FX.swift` |

## Known limits

- **Apps that draw their own interface** (some pro video and 3D apps, games) expose few buttons, and may ignore background clicks.
- **Browsers.** In Safari and Chrome, Hands types into fields and web editors, clicks, and scrolls pages and boxes inside them, all in the background. Other Chrome-based browsers (Edge, Brave, Arc) and Electron apps use the same route. Safari doesn't share a page's contents while its window is on another desktop, so Hands asks for the window on the current desktop (it can stay behind other windows). Firefox hasn't been tested.
- **Typing and key presses only go to an app's active window.** If the agent's window isn't the active one, Hands refuses rather than risk typing into another window.
- **Some menu commands only work with the app in front.** Hands turns shortcuts into their menu items, and does close, minimise, zoom and full screen with the window's own controls. A command the app greys out in the background (Save, for example) is reported as not done, never claimed.
- **Drag** is sent to the app in the background, but many apps (Safari, for one) only accept drags from the real mouse. Sliders are set through accessibility instead. **Hover** isn't supported.
- **Clicks and scrolls are checked.** Hands hovers and clicks like a mouse, scrolls with wheel clicks, then with the scroll bar, then trackpad-style, and compares the window before and after. It says so when nothing changed.
- **Steps take a second or two with Claude, a few seconds with Codex, longer with others** (see Choose the assistant). Claude Code, Codex and Antigravity stay running for the whole task rather than starting again for every step; Gemini still starts a fresh run per step. While you're still talking, Hands starts the assistant and plans the first step from the words so far, so the first action comes sooner after you let go (turn off with `defaults write com.andrewdo.hands planWhileTalking -bool false`).

See [CONTRIBUTING.md](CONTRIBUTING.md) for good first areas.

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Report safety problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
