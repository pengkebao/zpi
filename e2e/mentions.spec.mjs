// e2e/mentions.spec.mjs — @file mention palette + image attachments (issue #16).
//
//   @query   → search_files RPC (real backend, real git repo) → palette of paths
//   Enter    → input filled with "@path "
//   paste img → attachments strip chip; ✕ removes it
//
// Run: node e2e/mentions.spec.mjs

import { spawn, execFileSync } from 'node:child_process';
import { existsSync, rmSync, mkdirSync, writeFileSync } from 'node:fs';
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

const PORT = 18560;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-mentions-agent';
const CWD = '/tmp/zpi-mentions-cwd';

let passed = 0, failed = 0;
function check(name, cond, extra) {
  if (cond) { passed++; console.log(`  ok   ${name}`); }
  else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); }
}
async function until(page, fn, ms = 8000, label = 'condition') {
  const t0 = Date.now();
  for (;;) {
    const v = await page.evaluate(fn);
    if (v) return v;
    if (Date.now() - t0 > ms) throw new Error(`timeout: ${label}`);
    await new Promise((r) => setTimeout(r, 60));
  }
}

async function run() {
  // Fresh git repo with a few files to be found.
  rmSync(CWD, { recursive: true, force: true });
  mkdirSync(path.join(CWD, 'src'), { recursive: true });
  writeFileSync(path.join(CWD, 'src', 'core.zig'), 'const std = @import("std");\n');
  writeFileSync(path.join(CWD, 'src', 'server.zig'), 'const std = @import("std");\n');
  writeFileSync(path.join(CWD, 'README.md'), '# mentions e2e\n');
  execFileSync('git', ['init', '-q'], { cwd: CWD });
  execFileSync('git', ['add', '.'], { cwd: CWD });
  execFileSync('git', ['-c', 'user.email=e@e', '-c', 'user.name=e', 'commit', '-qm', 'init'], { cwd: CWD });

  rmSync(AGENT_DIR, { recursive: true, force: true });
  mkdirSync(AGENT_DIR, { recursive: true });
  writeFileSync(path.join(AGENT_DIR, 'models.json'), JSON.stringify({
    providers: {
      Mock: {
        baseUrl: `http://127.0.0.1:${PORT}`,
        apiKey: 'sk-test',
        models: [{ id: 'm', name: 'M', api: 'openai-completions', reasoning: false }],
      },
    },
  }));

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const zpiPort = PORT + 1;
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(zpiPort), '-m', 'Mock/m', '--thinking', 'off'], {
    cwd: CWD,
    env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT_DIR },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let zpiLog = '';
  zpi.stderr.on('data', (d) => (zpiLog += d));
  // Ensure the zpi child never outlives this spec (FATAL paths included), or
  // it holds the port and the next run can't bind.
  const killZpi = () => { try { zpi.kill('SIGKILL'); } catch {} };
  process.on('exit', killZpi);
  process.on('SIGINT', () => { killZpi(); process.exit(130); });
  process.on('SIGTERM', () => { killZpi(); process.exit(143); });
  await new Promise((r) => setTimeout(r, 2000));

  const page_ctx = await browser.newContext();
  await page_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const page = await page_ctx.newPage();
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  await page.goto(`http://127.0.0.1:${zpiPort}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 10000, 'connected');

  // ---- 1. @query → palette with scored file list ----
  console.log('\n[1] @query → file palette');
  await page.fill('#input', '');
  await page.type('#input', '@core');
  await until(page, () => {
    const p = document.getElementById('cmd-palette');
    return !p.hidden && p.querySelectorAll('.cmd').length >= 1;
  }, 8000, 'mention palette');
  const items = await page.evaluate(() =>
    [...document.querySelectorAll('#cmd-palette .cmd .n')].map((n) => n.textContent));
  check('palette lists @src/core.zig', items.includes('@src/core.zig'), JSON.stringify(items));
  check('no unrelated files (README not a subsequence match of "core")', !items.some((t) => t.includes('README')));

  // ---- 2. Enter → input filled with "@path " ----
  console.log('\n[2] pick → input filled');
  await page.keyboard.press('Enter');
  await until(page, () => document.getElementById('cmd-palette').hidden, 3000, 'palette closed');
  const val = await page.evaluate(() => document.getElementById('input').value);
  check('input is "@<path> "', val === '@src/core.zig ' || val === '@README.md ' || val.startsWith('@') && val.endsWith(' '), JSON.stringify(val));

  // ---- 3. empty query lists the repo; Escape closes ----
  console.log('\n[3] @ (empty query) + Escape');
  await page.evaluate(() => {
    const i = document.getElementById('input');
    i.value = '@';
    i.dispatchEvent(new Event('input', { bubbles: true }));
  });
  await until(page, () => {
    const p = document.getElementById('cmd-palette');
    return !p.hidden && p.querySelectorAll('.cmd').length >= 2;
  }, 8000, 'empty-query palette');
  const all = await page.evaluate(() =>
    [...document.querySelectorAll('#cmd-palette .cmd .n')].map((n) => n.textContent));
  check('lists tracked files', all.includes('@src/core.zig') && all.includes('@src/server.zig'), JSON.stringify(all));
  await page.keyboard.press('Escape');
  await until(page, () => document.getElementById('cmd-palette').hidden, 3000, 'palette closed on Escape');

  // ---- 4. image paste → attachment chip; ✕ removes ----
  console.log('\n[4] image paste → chip → remove');
  await page.evaluate(async () => {
    const b64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const file = new File([bytes], 'pixel.png', { type: 'image/png' });
    const dt = new DataTransfer();
    dt.items.add(file);
    document.getElementById('input').dispatchEvent(
      new ClipboardEvent('paste', { clipboardData: dt, bubbles: true, cancelable: true }));
  });
  await until(page, () => {
    const s = document.getElementById('attachments');
    return !s.hidden && s.querySelectorAll('.att').length === 1;
  }, 3000, 'attachment chip');
  const chip = await page.evaluate(() => {
    const s = document.getElementById('attachments');
    return { name: s.querySelector('.att-name')?.textContent, img: !!s.querySelector('img') };
  });
  check('chip shows name + thumbnail', chip.name === 'pixel.png' && chip.img, JSON.stringify(chip));
  await page.evaluate(() => document.querySelector('#attachments .att-x').click());
  const removed = await until(page, () => document.getElementById('attachments').hidden, 5000, 'chip removed');
  check('✕ removes the chip', !!removed);

  const e2 = errs.filter((t) => !t.includes('favicon'));
  check('no page errors', e2.length === 0, e2.slice(0, 3).join(' | '));

  await browser.close();
  zpi.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 600));
  zpi.kill('SIGKILL');
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
