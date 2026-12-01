# Demo film

`demo.html` is the whole 31-second film. Its motion is one paused [GSAP](https://gsap.com) timeline: `window.render(t)` seeks it to `t`, then paints the few things that are pure functions of time (typing, the waveform, the calculator display). GSAP's own clock is switched off and nothing is random, so any frame can be rendered on its own and always comes out the same.

Beats are timeline labels: `intro`, `toDesk`, `ask`, `split`, `work`, `show`, `code`, `outro`.

```bash
npm install
npm run render                                                     # hands-demo.mp4
node render.js . demo.html --snap 31 1920 1080 30 5.5 11.2 19.9   # stills to check
```

`render.js` renders with Chromium's software rasterizer and fixed colour and font settings, so the same `t` gives byte-identical frames between runs. It uses Playwright's browser, or any Chromium in the Playwright cache, or `CHROMIUM=<path>`.
