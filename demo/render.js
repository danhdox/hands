// node render.js <dir> <page.html> <out.mp4|--snap> <secs> <W> <H> [fps] [snapTimes...]
const { chromium } = require('playwright');
const http = require('http'), fs = require('fs'), path = require('path');
const { execFileSync } = require('child_process');
const [dir, pg, out, secs, w, h, fpsA, ...snaps] = process.argv.slice(2);
const fps = +(fpsA || 30), W = +w, H = +h;
const types = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.png': 'image/png', '.jpg': 'image/jpeg', '.svg': 'image/svg+xml' };
const srv = http.createServer((q, r) => {
  const f = path.join(dir, decodeURIComponent(q.url.split('?')[0]));
  fs.readFile(f, (e, d) => { if (e) { r.writeHead(404); r.end(); return } r.writeHead(200, { 'Content-Type': types[path.extname(f)] || 'application/octet-stream' }); r.end(d) });
}).listen(0, async () => {
  const port = srv.address().port;
  // Use Playwright's own browser if present, else any Chromium in the Playwright cache, or CHROMIUM=<path>.
  const fsx = require('fs'), os = require('os');
  let exe = process.env.CHROMIUM || chromium.executablePath();
  if (!fsx.existsSync(exe)) {
    const cache = path.join(os.homedir(), 'Library/Caches/ms-playwright');
    for (const d of fsx.existsSync(cache) ? fsx.readdirSync(cache).filter(n => /^chromium-\d+$/.test(n)).sort().reverse() : []) {
      for (const sub of ['chrome-mac-arm64', 'chrome-mac']) {
        for (const app of ['Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing', 'Chromium.app/Contents/MacOS/Chromium']) {
          const c = path.join(cache, d, sub, app);
          if (fsx.existsSync(c)) { exe = c; break; }
        }
        if (fsx.existsSync(exe)) break;
      }
      if (fsx.existsSync(exe)) break;
    }
  }
  // Software rendering with fixed colour and font settings, so the same t gives the same pixels every run.
  const b = await chromium.launch({ executablePath: exe, args: [...(process.env.WEBGL ? ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist'] : ['--disable-gpu', '--disable-gpu-compositing']), '--force-color-profile=srgb',
    '--disable-lcd-text', '--font-render-hinting=none', '--disable-partial-raster', '--disable-skia-runtime-opts'] });
  const p = await b.newPage({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
  p.on('pageerror', e => console.log('ERR', e.message));
  await p.goto(`http://127.0.0.1:${port}/${pg}`);
  await p.waitForFunction(() => window.ready === true, null, { timeout: 120000 });
  if (out === '--snap') {
    for (const t of snaps) { await p.evaluate(async t => { await window.render(+t) }, t); await p.screenshot({ path: path.join(process.env.SNAPDIR || '.', `snap_${t}.png`) }) }
  } else {
    const fd = fs.mkdtempSync(path.join(process.env.FRAMEDIR || '/tmp', 'fr-'));
    // SUB=n renders n samples across a 180-degree shutter per frame and averages them (motion blur).
    const N = Math.round(+secs * fps), SUB = +(process.env.SUB || 1);
    for (let i = 0; i < N; i++) {
      for (let k = 0; k < SUB; k++) {
        await p.evaluate(async t => { await window.render(t) }, i / fps + (SUB > 1 ? (k - (SUB - 1) / 2) * 0.5 / fps / SUB : 0));
        await p.screenshot({ path: `${fd}/f${String(i * SUB + k).padStart(6, '0')}.png` });
      }
      if (i % 90 === 0) console.log('frame', i, '/', N);
    }
    const vf = SUB > 1 ? [`tmix=frames=${SUB}`, `select='eq(mod(n,${SUB}),${SUB - 1})'`, `setpts=N/(${fps}*TB)`].join(',') : 'null';
    execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-framerate', String(fps * SUB), '-i', `${fd}/f%06d.png`, '-vf', vf, '-r', String(fps), '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '17', '-preset', 'slow', '-movflags', '+faststart', out]);
    fs.rmSync(fd, { recursive: true });
  }
  await b.close(); srv.close();
});
