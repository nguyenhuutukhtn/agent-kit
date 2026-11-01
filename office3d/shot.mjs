import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

if (process.env.CODEX_SANDBOX) { console.error('run on the host, not in a sandbox'); process.exit(2); }

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2); const focusIndex = args.indexOf('--focus');
const focus = focusIndex >= 0 ? args[focusIndex + 1] || '' : '';
const positional = focusIndex >= 0 ? args.filter((value, index) => index !== focusIndex && index !== focusIndex + 1) : args;
const fixture = positional[0] || 'busy';
const output = positional[1] || path.join(root, 'build', 'office3d-' + fixture + '.png');
const mime = { '.html': 'text/html', '.js': 'text/javascript', '.json': 'application/json', '.glb': 'model/gltf-binary' };
const server = http.createServer((request, response) => {
  const requested = decodeURIComponent((request.url || '/').split('?')[0]);
  const file = path.resolve(root, '.' + requested);
  if (!file.startsWith(root + path.sep)) { response.writeHead(403); response.end(); return; }
  fs.readFile(file, (error, data) => { if (error) { response.writeHead(404); response.end(); return; } response.writeHead(200, { 'content-type': mime[path.extname(file)] || 'application/octet-stream' }); response.end(data); });
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const browser = await chromium.launch({ channel: 'chrome', headless: true, args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader'] });
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  await page.goto('http://127.0.0.1:' + server.address().port + '/office3d/preview.html?fixture=' + encodeURIComponent(fixture), { waitUntil: 'load' });
  await page.waitForFunction(() => window.office3dReady, null, { timeout: 10000 }); await page.waitForTimeout(3000);
  if (focus) { await page.evaluate((room) => window.office3dFrameRoom && window.office3dFrameRoom(room), focus); await page.waitForTimeout(500); }
  await page.screenshot({ path: output, fullPage: true });
} finally { await browser.close(); server.close(); }
