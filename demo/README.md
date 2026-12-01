# Demo video

`demo.html` is the whole film: every frame is a function of time (`window.render(t)`), rendered with Playwright and encoded with ffmpeg.

```bash
npm i playwright
node render.js . demo.html hands-demo.mp4 31 1920 1080 30
node render.js . demo.html --snap 31 1920 1080 30 5.5 13.5 19.8   # stills to check
```
