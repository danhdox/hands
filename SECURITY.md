# Security

Hands can see the screen and act in other apps, so safety bugs matter more than usual.

Please report anything that lets Hands (or a page, document or other app it reads) approve system prompts, type secrets, move money, act without the user asking, or reach the control socket from another user, by opening a **private security advisory** on GitHub (Security → Report a vulnerability) rather than a public issue.

Notes on the design:

- Screenshots go to Claude through the user's own signed-in Claude Code. Nothing else leaves the Mac; speech is recognised on device where supported.
- The control socket for Claude Code (`~/Library/Application Support/Hands/control.sock`) is owner-only. Any process running as the same user can use it, as with other accessibility tools.
