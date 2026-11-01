import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HOST_ONLY = 'run on the host, not in a sandbox';
// The env marker is only one hint: a sandbox that blocks listening or Chrome launch is detected below too.
if (process.env.CODEX_SANDBOX) { console.error(HOST_ONLY); process.exit(2); }

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const args = process.argv.slice(2); const focusIndex = args.indexOf('--focus');
const focus = focusIndex >= 0 ? args[focusIndex + 1] || '' : '';
const positional = focusIndex >= 0 ? args.filter((value, index) => index !== focusIndex && index !== focusIndex + 1) : args;
const fixture = positional[0] || 'busy';
const output = positional[1] || path.join(root, 'build', 'office3d-' + fixture + '.png');
const mime = { '.html': 'text/html', '.js': 'text/javascript', '.json': 'application/json', '.glb': 'model/gltf-binary' };

// Only a sandbox denial is a "run this on the host" hint; anything else must surface as a real defect.
function sandboxDenied(error) {
  const code = String((error && (error.code || error.errno)) || '');
  const message = String((error && error.message) || error || '');
  return code === 'EPERM' || code === 'EACCES' || code === 'ENOTFOUND' || /EPERM|EACCES|spawn.*(?:denied|EPERM)/i.test(message);
}
// A blocked Chrome launch is also sandbox-shaped, and there the message may name the sandbox without a code.
// This broader match is only used on the launch path: a repo path containing "sandbox" is not a denial.
function launchDenied(error) { return sandboxDenied(error) || /sandbox/i.test(String((error && error.message) || error || '')); }

const server = http.createServer((request, response) => {
  const requested = decodeURIComponent((request.url || '/').split('?')[0]);
  const file = path.resolve(root, '.' + requested);
  if (!file.startsWith(root + path.sep)) { response.writeHead(403); response.end(); return; }
  fs.readFile(file, (error, data) => { if (error) { response.writeHead(404); response.end(); return; } response.writeHead(200, { 'content-type': mime[path.extname(file)] || 'application/octet-stream' }); response.end(data); });
});
let listenReject = null;
try {
  await new Promise((resolve, reject) => { listenReject = reject; server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  // The rejection listener exists only for the bind race: a later server error must not settle into it.
  if (listenReject) server.off('error', listenReject);
} catch (error) {
  // A sandbox that forbids binding a localhost port is as unusable as a blocked Chrome launch.
  if (sandboxDenied(error)) { console.error(HOST_ONLY); process.exit(2); }
  throw error;
}

// playwright-core is imported lazily so a sandbox without Chrome fails on launch, not on module load.
let chromium;
try { ({ chromium } = await import('playwright-core')); }
catch (error) { if (sandboxDenied(error)) { console.error(HOST_ONLY); process.exit(2); } server.close(); throw error; }
let browser;
try {
  browser = await chromium.launch({ channel: 'chrome', headless: true, args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader'] });
} catch (error) {
  server.close();
  if (launchDenied(error)) { console.error(HOST_ONLY); process.exit(2); }
  throw error;
}
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  await page.goto('http://127.0.0.1:' + server.address().port + '/office3d/preview.html?fixture=' + encodeURIComponent(fixture), { waitUntil: 'load' });
  await page.waitForFunction(() => window.office3dReady, null, { timeout: 10000 }); await page.waitForTimeout(3000);
  if (focus) { await page.evaluate((room) => window.office3dFrameRoom && window.office3dFrameRoom(room), focus); await page.waitForTimeout(500); }
  await page.screenshot({ path: output, fullPage: true });
} finally { await browser.close(); server.close(); }
