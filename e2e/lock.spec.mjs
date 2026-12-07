// e2e/lock.spec.mjs — session lock (spec §5.3), real end-to-end:
// two live `zpi gui` processes on the SAME session file. No transport mock:
// the real server does the real locking and the real SSE carries the events.
//
//   A acquires the lock at startup → B switches into A's session → B is
//   refused (locked) and goes read-only with a banner + 接管 → B takes over
//   → A's next prompt detects the lost lock and A goes read-only.
//
// Run: node e2e/lock.spec.mjs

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

const PORT_A = 18500, PORT_B = 18501;
const TOKEN = '0123456789abcdef0123456789abcdef';
const CWD = '/tmp/zpi-lock-e2e';

let passed = 0, failed = 0;
function check(name, cond, extra) {
  if (cond) { passed++; console.log(`  ok   ${name}`); }
  else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); }
}
async function until(page, fn, ms = 5000, label = 'condition') {
  const t0 = Date.now();
  for (;;) {
    const v = await page.evaluate(fn);
    if (v) return v;
    if (Date.now() - t0 > ms) throw new Error(`timeout: ${label}`);
    await new Promise((r) => setTimeout(r, 50));
  }
}
// Fire an RPC and resolve with its response (via the page's SSE stream).
// page.evaluate passes ONE arg, so the call site sends { type, params }.
const doRpc = ({ type, params = {} }) => new Promise((res) => {
  const id = 'rpc' + Math.random().toString(36).slice(2);
  const es = new EventSource('/api/events');
  const to = setTimeout(() => { es.close(); res({ timeout: true }); }, 6000);
  es.onmessage = (e) => {
    const m = JSON.parse(e.data);
    if (m.id === id) { es.close(); clearTimeout(to); res(m); }
  };
  fetch('/api/rpc', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ type, id, ...params }) });
});

async function run() {
  rmSync(CWD, { recursive: true, force: true });
  mkdirSync(CWD, { recursive: true });

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const env = { ...process.env, ZPI_GUI_TOKEN: TOKEN };
  const A = spawn(ZPI, ['gui', '--no-browser', '--port', String(PORT_A), '-m', 'GLM/glm-5.3-flash', '--thinking', 'off'], { cwd: CWD, env, stdio: ['ignore', 'pipe', 'pipe'] });
  const B = spawn(ZPI, ['gui', '--no-browser', '--port', String(PORT_B), '-m', 'GLM/glm-5.3-flash', '--thinking', 'off'], { cwd: CWD, env, stdio: ['ignore', 'pipe', 'pipe'] });
  await new Promise((r) => setTimeout(r, 2000));

  // A's session path (A owns its lock at startup).
  const pageA_ctx = await browser.newContext();
  await pageA_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const pageA = await pageA_ctx.newPage();
  const errsA = [];
  pageA.on('pageerror', (e) => errsA.push(String(e)));
  await pageA.goto(`http://127.0.0.1:${PORT_A}/?token=${TOKEN}`);
  await until(pageA, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'A connected');
  const stA = await pageA.evaluate(doRpc, { type: 'get_state' });
  const pathA = stA?.data?.sessionFile;
  check('A has a session file', !!pathA, JSON.stringify(stA?.data || {}).slice(0, 120));
  // Give A's session real content (a fresh session file is created lazily on
  // first write, so B can only open it once it exists on disk). The prompt
  // itself fails (no provider) but the user-message entry is appended first.
  await pageA.evaluate(doRpc, { type: 'prompt', params: { message: 'seed' } });
  await new Promise((r) => setTimeout(r, 400));

  const pageB_ctx = await browser.newContext();
  await pageB_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const pageB = await pageB_ctx.newPage();
  const errsB = [];
  pageB.on('pageerror', (e) => errsB.push(String(e)));
  await pageB.goto(`http://127.0.0.1:${PORT_B}/?token=${TOKEN}`);
  await until(pageB, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'B connected');

  // ---- B switches into A's session → refused (locked) ----
  console.log('\n[1] B switches into A\'s session → locked + banner');
  const sw = await pageB.evaluate(doRpc, { type: 'switch_session', params: { name: pathA } });
  check('switch_session refused with error:locked', sw.success === false && sw.error === 'locked', JSON.stringify(sw).slice(0, 160));
  check('refusal carries the holder (frontend+pid)', sw.data && sw.data.frontend && sw.data.pid != null, JSON.stringify(sw.data || {}));

  await until(pageB, () => !document.getElementById('lock-banner').hidden, 4000, 'B banner');
  const b1 = await pageB.evaluate(() => ({
    text: document.getElementById('lock-text').textContent,
    inputDisabled: document.getElementById('input').disabled,
    takeoverVisible: !document.getElementById('lock-takeover').hidden,
  }));
  check('B banner shows holder + 只读', b1.text.includes('pid') && b1.text.includes('只读'), b1.text);
  check('B input disabled (read-only)', b1.inputDisabled);
  check('B takeover button visible', b1.takeoverVisible);

  // ---- B takes over → B becomes the writer ----
  console.log('\n[2] B takes over → B is the writer');
  await pageB.click('#lock-takeover');
  await until(pageB, () => document.getElementById('lock-banner').hidden, 5000, 'B banner cleared');
  const b2 = await pageB.evaluate(() => ({ inputDisabled: document.getElementById('input').disabled, banner: document.getElementById('lock-banner').hidden }));
  check('B input re-enabled after takeover', !b2.inputDisabled);
  check('B banner cleared', b2.banner);

  // ---- A's next prompt detects the lost lock → A goes read-only ----
  console.log('\n[3] A detects the lost lock on its next prompt');
  await pageA.evaluate(doRpc, { type: 'prompt', params: { message: 'x' } });
  await until(pageA, () => !document.getElementById('lock-banner').hidden, 5000, 'A banner');
  const a1 = await pageA.evaluate(() => ({
    text: document.getElementById('lock-text').textContent,
    inputDisabled: document.getElementById('input').disabled,
  }));
  // A is now read-only against B. It can end in either "lost" (we were the
  // owner, the file moved — holder unknown, no pid) or "locked" (B, still
  // alive, holds it — names the pid). Both are correct read-only states.
  check('A banner shows read-only (只读)', a1.text.includes('只读'), a1.text);
  check('A input disabled (read-only)', a1.inputDisabled);

  const errs = [...errsA, ...errsB].filter((t) => !t.includes('favicon'));
  check('no page errors', errs.length === 0, errs.slice(0, 3).join(' | '));

  await browser.close();
  A.kill('SIGINT'); B.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 600));
  A.kill('SIGKILL'); B.kill('SIGKILL');
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
