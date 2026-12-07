// e2e/theme.spec.mjs — US-003 theme frontend. The backend (issue #19) puts
// the active pi theme in get_state as {name, appearance, tokens:{…#hex}};
// the frontend (this issue) applies the tokens as CSS custom properties on
// <html> so the whole UI re-colors. We verify:
//   1. with a CUSTOM theme in settings.json, the page's computed --accent /
//      --bg / body background reflect the theme's hex values (not the
//      built-in defaults).
//   2. with NO theme (default dark), the built-in CSS defaults apply.
//
// Run: node e2e/theme.spec.mjs

import { spawn } from 'node:child_process';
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
const AGENT_DIR = '/tmp/zpi-theme-agent';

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

// The custom theme: a distinct accent + light appearance so bg is #f5f5f5
// (the built-in dark bg is #0f1113, so a match proves the theme applied).
// NOTE: pi's theme JSON uses `colors` (not `tokens`) — the backend's
// Theme.fromJson reads the `colors` object. `tokens` is the shape the
// backend EMITS in get_state, not the on-disk format.
const CUSTOM = {
  name: 'e2e-custom',
  appearance: 'light',
  colors: {
    accent: '#123456',
    text: '#112233',
    userMessageBg: '#0a0b0c',
    border: '#778899',
    success: '#11aa22',
    error: '#cc1122',
    warning: '#cc9900',
    muted: '#889977',
    dim: '#556677',
    bg: '#f5f5f5',
  },
};

function agentDirWithTheme(themeJson) {
  rmSync(AGENT_DIR, { recursive: true, force: true });
  mkdirSync(AGENT_DIR + '/themes', { recursive: true });
  if (themeJson) {
    writeFileSync(AGENT_DIR + '/themes/e2e.json', JSON.stringify(themeJson));
    writeFileSync(AGENT_DIR + '/settings.json', JSON.stringify({ theme: 'e2e' }));
  } else {
    writeFileSync(AGENT_DIR + '/settings.json', '{}');
  }
}

async function bootAndPaint(pw, port) {
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(port), '-m', 'Mock/m', '--thinking', 'off'], {
    cwd: root,
    env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT_DIR },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let zpiLog = '';
  zpi.stderr.on('data', (d) => (zpiLog += d));
  zpi.stdout.on('data', (d) => (zpiLog += d));
  process.on('exit', () => { try { zpi.kill('SIGKILL'); } catch {} });
  await new Promise((r) => setTimeout(r, 2000));
  const page_ctx = await browser.newContext();
  await page_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const page = await page_ctx.newPage();
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  page.on('console', (m) => { if (m.type() === 'error') errs.push(m.text()); });
  await page.goto(`http://127.0.0.1:${port}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'connected');
  return { browser, zpi, page, errs, zpiLog: () => zpiLog };
}

async function run() {
  const pw = loadPlaywright();

  // ---- 1. custom theme applied from settings.json ----
  console.log('\n[1] custom theme applied');
  agentDirWithTheme(CUSTOM);
  let h = await bootAndPaint(pw, PORT);
  try {
    const vars = await until(h.page, () => {
      const cs = getComputedStyle(document.documentElement);
      return cs.getPropertyValue('--accent').trim() === '#123456'
        ? { accent: cs.getPropertyValue('--accent').trim(),
            bg: cs.getPropertyValue('--bg').trim(),
            text: cs.getPropertyValue('--text').trim(),
            bodyBg: getComputedStyle(document.body).backgroundColor }
        : false;
    }, 8000, 'custom --accent applied');
    check('--accent = #123456', vars.accent === '#123456', vars.accent);
    check('--bg = #f5f5f5 (light appearance)', vars.bg === '#f5f5f5', vars.bg);
    check('--text = #112233', vars.text === '#112233', vars.text);
    // body background should be rgb(245, 245, 245) — computed from --bg.
    check('body background follows --bg', /rgb\(\s*245,\s*245,\s*245\s*\)/.test(vars.bodyBg), vars.bodyBg);
    // Regression guard (issue #20 bug): the UI must actually re-color, not just
    // set inline vars on <html>. We probe the REAL CSS classes (not raw var()
    // refs — those would resolve to the inline var regardless of whether
    // app.css uses the matching name). Before the fix, app.css used --ok / --err
    // / --user-bg while the backend set --success / --error / --userMessageBg,
    // so .msg.user / .conn[data-state=ok] fell back to the :root defaults and
    // never showed the theme's colors.
    const probed = await h.page.evaluate(() => {
      const user = document.createElement('div'); user.className = 'msg user';
      const conn = document.createElement('span'); conn.className = 'conn'; conn.dataset.state = 'ok';
      document.body.appendChild(user); document.body.appendChild(conn);
      const out = { userBg: getComputedStyle(user).backgroundColor,
                    connColor: getComputedStyle(conn).color };
      user.remove(); conn.remove();
      return out;
    });
    // .msg.user background = theme userMessageBg #0a0b0c (default is #213b49).
    check('.msg.user re-colors to theme userMessageBg', /rgb\(\s*10,\s*11,\s*12\s*\)/.test(probed.userBg), probed.userBg);
    // .conn[data-state=ok] color = theme success #11aa22 (default is #68b78d).
    check('.conn[ok] re-colors to theme success', /rgb\(\s*17,\s*170,\s*34\s*\)/.test(probed.connColor), probed.connColor);
    check('data-theme=light set', await h.page.evaluate(() => document.documentElement.getAttribute('data-theme') === 'light'));
    // No JS errors while applying the theme.
    check('no console errors (custom)', h.errs.length === 0, h.errs.slice(0, 3).join(' | '));
  } finally {
    await h.browser.close();
    h.zpi.kill('SIGKILL');
  }

  // ---- 2. no theme → backend falls back to the builtin dark theme ----
  console.log('\n[2] default dark (no theme in settings)');
  agentDirWithTheme(null);
  h = await bootAndPaint(pw, PORT + 1);
  try {
    // With no theme configured, the backend returns the builtin `dark` theme
    // (accent #a798d7, appearance dark → bg #0f1113). The frontend applies it,
    // so --accent must be the builtin value, NOT the custom #123456 from case 1.
    const vars = await until(h.page, () => {
      const cs = getComputedStyle(document.documentElement);
      const accent = cs.getPropertyValue('--accent').trim();
      return accent === '#a798d7' ? { accent, bg: cs.getPropertyValue('--bg').trim() } : false;
    }, 8000, 'builtin dark --accent applied');
    check('--accent = builtin dark #a798d7 (not the custom value)', vars.accent === '#a798d7', vars.accent);
    check('--bg = #0f1113 (dark appearance)', vars.bg === '#0f1113', vars.bg);
    check('data-theme=dark set', await h.page.evaluate(() => document.documentElement.getAttribute('data-theme') === 'dark'));
    check('no console errors (default)', h.errs.length === 0, h.errs.slice(0, 3).join(' | '));
  } finally {
    await h.browser.close();
    h.zpi.kill('SIGKILL');
  }
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
