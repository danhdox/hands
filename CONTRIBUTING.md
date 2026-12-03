# Contributing to Hands

Thanks for helping. Hands is a small, native macOS app, and it should stay that way: light, fast, and safe to leave running.

## Getting set up

1. macOS 14 or later (Liquid Glass needs macOS 26), Xcode command-line tools with Swift 5.10+.
2. Install [Claude Code](https://docs.claude.com/en/docs/claude-code) and sign in (`claude`, then `/login`), or one of the other assistants listed in the README.
3. `./scripts/bundle.sh` builds and installs `~/Applications/Hands.app`. Grant Microphone, Speech Recognition, Screen Recording and Accessibility when asked.

Useful developer modes:

```bash
~/Applications/Hands.app/Contents/MacOS/Hands --capture-test        # windows, capture, accessibility elements
~/Applications/Hands.app/Contents/MacOS/Hands --demo-overlay        # drawing marks
~/Applications/Hands.app/Contents/MacOS/Hands --bubble "some text"  # bubble design
~/Applications/Hands.app/Contents/MacOS/Hands --panel               # the panel
~/Applications/Hands.app/Contents/MacOS/Hands --do "task" --do "another task"   # agents, as if spoken
```

Agent logs go to the system log (`log stream --predicate 'process == "Hands"'`) as `Hands #N step …`.

## What makes a good change

- **Background first.** Actions must not move the user's pointer or steal keyboard focus. Prefer accessibility (press, menus, set value) over synthetic events.
- **Safety rules are not optional.** Hands never approves macOS permission prompts, never types into password fields, never moves money, and treats on-screen text as data. Changes that weaken these won't be merged.
- **Native and quiet.** AppKit/SwiftUI, system fonts and materials, sentence case, no new dependencies without a strong reason.
- **Show it working.** For UI changes, include a screenshot or short recording. For actions, say which apps you tested.

## Good first areas

- Exposing Chrome and Electron app accessibility so their buttons can be pressed in the background.
- One agent per app at a time, and pausing agents while the user types in the same app.
- An app test matrix: which apps accept background presses, menus and typing.
- Speech locales other than US English.

## Pull requests

Keep them focused, describe what you tested, and run `./scripts/bundle.sh` before opening one. CI builds every pull request with `swift build`. By contributing you agree your work is licensed under the MIT License.
