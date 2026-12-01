// node render.js <dir> <page.html> <out.mp4|--snap> <secs> <W> <H> [fps] [snapTimes...]
const { chromium } = require('playwright');
const http = require('http'), fs = require('fs'), path = require('path');
const { execFileSync } = require('child_process');
const [dir, pg, out, secs, w, h, fpsA, ...snaps] = process.argv.slice(2);
const fps = +(fpsA || 30), W = +w, H = +h;
const types = { '.html': 'text/html', '.js': 'text/javascript', '.png': 'image/png', '.jpg': 'image/jpeg', '.svg': 'image/svg+xml' };
const srv = http.createServer((q, r) => {
  const f = path.join(dir, decodeURIComponent(q.url.split('?')[0]));
  fs.readFile(f, (e, d) => { if (e) { r.writeHead(404); r.end(); return } r.writeHead(200, { 'Content-Type': types[path.extname(f)] || 'application/octet-stream' }); r.end(d) });
}).listen(0, async () => {
  const port = srv.address().port;
  const b = await chromium.launch();
  const p = await b.newPage({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
  p.on('pageerror', e => console.log('ERR', e.message));
  await p.goto(`http://127.0.0.1:${port}/${pg}`);
  await p.waitForFunction(() => window.ready === true, null, { timeout: 120000 });
  if (out === '--snap') {
    for (const t of snaps) { await p.evaluate(async t => { await window.render(+t) }, t); await p.screenshot({ path: path.join(process.env.SNAPDIR || '.', `snap_${t}.png`) }) }
  } else {
    const fd = fs.mkdtempSync(path.join(process.env.FRAMEDIR || '/tmp', 'fr-'));
    const N = Math.round(+secs * fps);
    for (let i = 0; i < N; i++) {
      await p.evaluate(async t => { await window.render(t) }, i / fps);
      await p.screenshot({ path: `${fd}/f${String(i).padStart(5, '0')}.png` });
      if (i % 90 === 0) console.log('frame', i, '/', N);
    }
    execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-framerate', String(fps), '-i', `${fd}/f%05d.png`, '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '17', '-preset', 'slow', '-movflags', '+faststart', out]);
    fs.rmSync(fd, { recursive: true });
  }
  await b.close(); srv.close();
});
