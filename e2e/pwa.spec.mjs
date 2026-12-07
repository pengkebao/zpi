// e2e/pwa.spec.mjs — US-004 PWA shell. Verifies:
//   1. /manifest.webmanifest is 200 + valid JSON with 192/512 icons
//   2. /sw.js is 200 + contains the cache logic
//   3. /icons/192.png + /icons/512.png are 200 + valid PNG (magic bytes)
//   4. OFFLINE: after the SW precaches, context.setOffline(true) + reload →
//      the app shell still paints (brand "zpi" + a connection indicator),
//      served from the service worker cache.
//
// Unlike the other specs, this one KEEPS the service worker enabled (that's
// the whole point). The SW is versioned (zpi-static-0.2.0) and is cleared on
// browser close, so it never leaks between runs.
//
// Run: node e2e/pwa.spec.mjs

import { spawn } from 'node:child_process';
import { existsSync, rmSync, mkdirSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.join(here, '..');
const require = createRequire(import.meta.url);

function loadPlaywright() {
  for (const c of ['playwright', path.join(process.env.HOME, '.hermes/node/lib/node_modules/@playwright/mcp/node_modules/playwright')]) {
    try { return require(c); } catch {}
  }
  throw new Error('playwright not found');
}
const ZPI = process.env.ZPI_BIN || path.join(root, 'zig-out', 'bin', 'zpi');
if (!existsSync(ZPI)) { console.error(`zpi binary not found: ${ZPI} (run: zig build)`); process.exit(2); }

const PORT = 18580;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-pwa-agent';

let passed = 0, failed = 0;
function check(name, cond, extra) {
  if (cond) { passed++; console.log(`  ok   ${name}`); }
  else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); }
}
async function until(page, fn, ms = 10000, label = 'condition') {
  const t0 = Date.now();
  for (;;) {
    const v = await page.evaluate(fn);
    if (v) return v;
    if (Date.now() - t0 > ms) throw new Error(`timeout: ${label}`);
    await new Promise((r) => setTimeout(r, 60));
  }
}

function pngOk(bytes) {
  return bytes.length > 8 && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47;
}

async function run() {
  rmSync(AGENT_DIR, { recursive: true, force: true });
  mkdirSync(AGENT_DIR, { recursive: true });

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(PORT), '-m', 'Mock/m', '--thinking', 'off'], {
    cwd: root,
    env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT_DIR },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  process.on('exit', () => { try { zpi.kill('SIGKILL'); } catch {} });
  await new Promise((r) => setTimeout(r, 2000));
  const base = `http://127.0.0.1:${PORT}`;

  // ---- 1-3. HTTP surface: manifest, sw, icons ----
  console.log('\n[1] PWA HTTP surface');
  const man = await fetch(`${base}/manifest.webmanifest`);
  check('manifest 200', man.status === 200, String(man.status));
  const manJson = await man.json().catch(() => null);
  check('manifest valid JSON', !!manJson);
  check('manifest name=zpi', manJson && manJson.name === 'zpi');
  check('manifest display=standalone', manJson && manJson.display === 'standalone');
  check('manifest has 192+512 icons', manJson && Array.isArray(manJson.icons) &&
    manJson.icons.some((i) => i.sizes === '192x192') && manJson.icons.some((i) => i.sizes === '512x512'));

  const sw = await fetch(`${base}/sw.js`);
  check('sw.js 200', sw.status === 200, String(sw.status));
  const swText = await sw.text();
  check('sw.js has cache logic', /caches\.open|cache\.addAll|caches\.match/.test(swText));
  check('sw.js precaches index', swText.includes("'/'") || swText.includes('"/"'));

  // Icons are behind the token (unlike sw.js/manifest, which the browser
  // fetches pre-auth). The browser SW precaches them with the cookie, so the
  // offline shell works; here we verify the authenticated surface directly.
  for (const size of [192, 512]) {
    const r = await fetch(`${base}/icons/${size}.png`, { headers: { cookie: `zpi_token=${TOKEN}` } });
    check(`/icons/${size}.png 200`, r.status === 200, String(r.status));
    const buf = Buffer.from(await r.arrayBuffer());
    check(`/icons/${size}.png valid PNG`, pngOk(buf), `len=${buf.length}`);
  }

  // ---- 4. offline shell ----
  console.log('\n[2] offline shell (SW precache → setOffline → reload)');
  const ctx = await browser.newContext();
  const page = await ctx.newPage();
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  await page.goto(`${base}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'connected (online)');

  // Wait for the SW to have precached the whole shell (poll the cache
  // directly; the version string is read from the served sw.js).
  await until(page, async () => {
    const sw = await (await fetch('/sw.js')).text();
    const m = sw.match(/VERSION = '([^']+)'/);
    if (!m) return false;
    const cache = await caches.open('zpi-static-' + m[1]);
    const keys = await cache.keys();
    return keys.length >= 8; // all precached entries present
  }, 8000, 'shell precached');

  // Go offline and reload: the shell must still paint from cache.
  await ctx.setOffline(true);
  await page.reload({ waitUntil: 'domcontentloaded' });
  await until(page, () => {
    const brand = document.querySelector('.brand')?.textContent || '';
    const conn = document.getElementById('conn')?.textContent || '';
    return brand.includes('zpi') && conn.length > 0;
  }, 8000, 'offline shell painted');
  const offlineBrand = await page.evaluate(() => (document.querySelector('.brand')?.textContent || '').includes('zpi'));
  check('offline: brand "zpi" visible', offlineBrand);
  const offlineConn = await page.evaluate(() => document.getElementById('conn')?.textContent || '');
  check('offline: connection indicator present', offlineConn.length > 0, JSON.stringify(offlineConn));
  check('offline: no JS errors', errs.length === 0, errs.slice(0, 3).join(' | '));

  await ctx.close();
  await browser.close();
  zpi.kill('SIGKILL');
  await new Promise((r) => setTimeout(r, 300));
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
