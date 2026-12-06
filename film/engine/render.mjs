// render.mjs [start end step out]: renders the film's frames (PNG, 30 fps) with headless Chrome.
//   node engine/render.mjs            all frames into film/frames
//   node engine/render.mjs 12 12.1 1  frames between two times (seconds)
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';  // npm install playwright-core, then npx playwright install chromium
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const [a = 0, b = 75, step = 1, outDir = path.join(root, 'frames')] = process.argv.slice(2);
const FPS = 30;
const types = { '.html': 'text/html', '.png': 'image/png', '.jpg': 'image/jpeg' };
const server = http.createServer((req, res) => {
  const url = decodeURIComponent(req.url.split('?')[0]);
  const file = url === '/' ? path.join(root, 'engine/index.html') : path.join(root, url);
  fs.readFile(file, (err, data) => { if (err) { res.writeHead(404); res.end(); } else { res.writeHead(200, { 'content-type': types[path.extname(file)] || 'application/octet-stream' }); res.end(data); } });
}).listen(0);
await new Promise(r => server.once('listening', r));
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width: 1920, height: 1080 } });
page.on('pageerror', e => console.error('page error:', e.message));
await page.goto(`http://localhost:${server.address().port}/`);
await page.evaluate(() => window.ready);
fs.mkdirSync(outDir, { recursive: true });
const first = Math.round(Number(a) * FPS), last = Math.round(Number(b) * FPS);
let done = 0;
for (let f = first; f < last; f += Number(step)) {
  await page.evaluate(t => window.render(t), f / FPS);
  const buf = await page.locator('canvas').screenshot({ type: 'png' });
  fs.writeFileSync(path.join(outDir, `f${String(f).padStart(5, '0')}.png`), buf);
  if (++done % 100 === 0) console.log(`frame ${f} (${(f / FPS).toFixed(1)} s)`);
}
await browser.close(); server.close();
console.log(`wrote ${done} frames to ${outDir}`);
