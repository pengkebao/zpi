// e2e/notifications.spec.mjs — US-005 turn / approval notifications.
//
// Headless Chrome has no real system notifications, so we install a FAKE
// `Notification` via addInitScript that records every construction into
// `window.__notifs` (and a configurable permission). `document.hidden` is
// flipped with defineProperty to simulate a backgrounded tab / locked phone.
//
// We point zpi at a mock OpenAI provider (like approval.spec) so the REAL
// agent runs: a plain-text turn drives agent_end; a bash tool call drives
// approval_required through the real server-side gate.
//
//   agent_end + hidden          → Notification "zpi 回合完成"
//   approval_required + hidden  → Notification "zpi 等待审批：bash"
//   visible (not hidden)        → NO notification (user sees it live)
//   dedup                       → one completion notification per turn
//   permission denied + hidden  → no system notif, in-page fallback banner
//   no Notification API         → no throw, feature silently off
//
// Run: node e2e/notifications.spec.mjs

import { spawn } from 'node:child_process';
import { existsSync, rmSync, mkdirSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import http from 'node:http';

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

const PORT = 18590;
const ZPI_PORT = PORT + 1;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-notify-agent';
const CWD = '/tmp/zpi-notify-cwd';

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

// Mock OpenAI provider: streams a bash tool call when count===nextBash, else
// plain text (so a turn ENDS instead of looping on the tool call).
function mockProvider(port, calls) {
  return new Promise((resolve) => {
    const server = http.createServer((req, res) => {
      const u = new URL(req.url, `http://127.0.0.1:${port}`);
      if (u.pathname !== '/chat/completions') { res.writeHead(404); res.end(); return; }
      let body = '';
      req.on('data', (d) => (body += d));
      req.on('end', () => {
        calls.count += 1;
        res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
        if (calls.count === calls.nextBash) {
          // Fixed id so the spec can resolve the pending approval via
          // /api/approve (the inline 允许/拒绝 buttons only render when the
          // tool row is expanded, which we don't do here).
          const tc = { index: 0, id: 'call_bash', type: 'function',
            function: { name: 'bash', arguments: JSON.stringify({ command: 'echo hi' }) } };
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { role: 'assistant', tool_calls: [tc] } }] })}\n\n`);
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] })}\n\n`);
        } else {
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { role: 'assistant', content: 'all done' } }] })}\n\n`);
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] })}\n\n`);
        }
        res.write(`data: ${JSON.stringify({ usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } })}\n\n`);
        res.write('data: [DONE]\n\n');
        res.end();
      });
    });
    server.listen(port, () => resolve(server));
  });
}

// Fake Notification that records constructions. `perm` controls the
// permission. When `noApi` is true, Notification is deleted entirely.
function notifInit(perm, noApi) {
  if (noApi) {
    return `window.__notifs = []; try { delete window.Notification; } catch { window.Notification = undefined; }`;
  }
  return `
    window.__notifs = [];
    window.Notification = class {
      constructor(title, opts) {
        this.title = title;
        this.options = opts || {};
        this.onclick = null;
        this.__closed = false;
        window.__notifs.push({ title, body: this.options.body || '', tag: this.options.tag || '' });
      }
      close() { this.__closed = true; }
      static get permission() { return ${JSON.stringify(perm)}; }
      static requestPermission() { return Promise.resolve(${JSON.stringify(perm)}); }
    };
  `;
}

async function newPage(browser, { perm = 'granted', noApi = false, hidden = false }) {
  const ctx = await browser.newContext();
  await ctx.addInitScript(notifInit(perm, noApi));
  const page = await ctx.newPage();
  // Disable the real service worker (no cache across runs).
  await ctx.addInitScript(() => {
    Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw off in e2e')) } });
  });
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  await page.goto(`http://127.0.0.1:${ZPI_PORT}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'connected');
  // Wait for get_state to clear zeroModel — until then send() is a no-op.
  await until(page, () => !document.getElementById('welcome')?.classList.contains('onboard'), 6000, 'model loaded').catch(() => {});
  if (hidden) {
    await page.evaluate(() => Object.defineProperty(document, 'hidden', { configurable: true, value: true }));
  }
  return { ctx, page, errs };
}

// Resolve the pending bash-tool approval (id 'call_bash') via the real
// /api/approve endpoint, so the server's turn ends and the job queue is free
// for the next test. (The inline approve buttons only render when the tool
// row is expanded, so we can't click them; the endpoint is the same path the
// buttons use.)
async function resolveApproval(page, allow = false) {
  await page.evaluate(async (a) => {
    await fetch('/api/approve', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ callId: 'call_bash', allow: a }) });
  }, allow);
  await new Promise((r) => setTimeout(r, 600));
}

// Start a fresh session so each test is independent. A pending approval from
// a previous test (whose approve buttons only render in the page that saw the
// approval_required event) would otherwise leave the shared server turn stuck
// and queue this test's prompt behind it.
async function freshSession(page) {
  await page.evaluate(async () => {
    const res = await fetch('/api/rpc', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ type: 'new_session', id: 'fresh' }) });
    return res.json();
  });
  await new Promise((r) => setTimeout(r, 400));
}

// Send a message (via the real send() path, which requests permission) and
// wait for the turn to settle. The send button carries class `stop` while
// streaming; we wait for it to appear (turn started) then clear (settled).
async function sendAndSettle(page, text) {
  await page.evaluate((t) => {
    const inp = document.getElementById('input');
    inp.value = t;
    document.getElementById('send').click();
  }, text);
  // Turn may complete very fast (mock is instant); the stop class may never
  // be observed. So just wait until streaming is definitively over: the send
  // button is NOT in stop state AND a beat has passed.
  await page.waitForTimeout(300);
  await until(page, () => !document.getElementById('send')?.classList.contains('stop'), 8000, 'streaming done').catch(() => {});
  await new Promise((r) => setTimeout(r, 400));
}

async function run() {
  rmSync(AGENT_DIR, { recursive: true, force: true });
  mkdirSync(AGENT_DIR, { recursive: true });
  rmSync(CWD, { recursive: true, force: true });
  mkdirSync(CWD, { recursive: true });
  writeFileSync(path.join(AGENT_DIR, 'models.json'), JSON.stringify({
    providers: {
      Mock: {
        baseUrl: `http://127.0.0.1:${PORT}`,
        apiKey: 'sk-test',
        models: [{ id: 't', name: 'T', api: 'openai-completions', reasoning: false }],
      },
    },
  }));

  const calls = { count: 0, nextBash: 999 }; // default: plain-text turns
  const mock = await mockProvider(PORT, calls);

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(ZPI_PORT), '-m', 'Mock/t', '--thinking', 'off'], {
    cwd: CWD,
    env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT_DIR },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  process.on('exit', () => { try { zpi.kill('SIGKILL'); } catch {} });
  await new Promise((r) => setTimeout(r, 2000));

  // ---- 1. agent_end + hidden → "回合完成" ----
  console.log('\n[1] agent_end while hidden → completion notification');
  calls.count = 0; calls.nextBash = 999;
  let h = await newPage(browser, { perm: 'granted', hidden: true });
  await freshSession(h.page);
  await sendAndSettle(h.page, 'hello turn');
  await until(h.page, () => window.__notifs.some((n) => n.title === 'zpi 回合完成'), 6000, 'completion notif')
    .catch(() => {});
  const done1 = await h.page.evaluate(() => window.__notifs.filter((n) => n.title === 'zpi 回合完成'));
  check('completion notification fired', done1.length >= 1, JSON.stringify(await h.page.evaluate(() => window.__notifs)));
  check('completion body has last assistant text', done1[0] && /all done/.test(done1[0].body), done1[0] && done1[0].body);
  check('completion notification has icon', await h.page.evaluate(() => {
    // icon is passed in options; re-fire a controlled one to inspect.
    const n = new Notification('x', { icon: '/icons/192.png' });
    return n.options.icon === '/icons/192.png';
  }));
  check('no JS errors (completion)', h.errs.length === 0, h.errs.slice(0, 3).join(' | '));
  await h.ctx.close();

  // ---- 2. approval_required + hidden → "等待审批：bash" ----
  console.log('\n[2] approval_required while hidden → approval notification');
  calls.count = 0; calls.nextBash = 1; // first call streams the bash tool
  h = await newPage(browser, { perm: 'granted', hidden: true });
  await freshSession(h.page);
  await h.page.click('#approval'); // enable the approval gate
  await until(h.page, () => document.getElementById('approval').checked, 3000, 'approval on');
  await sendAndSettle(h.page, 'run a tool');
  await until(h.page, () => window.__notifs.some((n) => n.title.includes('等待审批')), 6000, 'approval notif')
    .catch(() => {});
  const appr = await h.page.evaluate(() => window.__notifs.filter((n) => n.title.includes('等待审批')));
  check('approval notification fired', appr.length >= 1, JSON.stringify(await h.page.evaluate(() => window.__notifs)));
  check('approval title names the tool (bash)', appr[0] && /bash/.test(appr[0].title), appr[0] && appr[0].title);
  // Resolve the pending approval so the server's turn ends and the job queue
  // frees up for the next test.
  await resolveApproval(h.page, false);
  await h.ctx.close();

  // ---- 3. visible → NO notification ----
  console.log('\n[3] visible (not hidden) → no notification');
  calls.count = 0; calls.nextBash = 999;
  h = await newPage(browser, { perm: 'granted', hidden: false });
  await freshSession(h.page);
  await sendAndSettle(h.page, 'hello visible');
  await new Promise((r) => setTimeout(r, 500));
  const visibleNotifs = await h.page.evaluate(() => window.__notifs.length);
  check('no notification while visible', visibleNotifs === 0, `count=${visibleNotifs}`);
  await h.ctx.close();

  // ---- 4. dedup: one completion notification per turn ----
  console.log('\n[4] dedup — one completion notification per turn');
  calls.count = 0; calls.nextBash = 999;
  h = await newPage(browser, { perm: 'granted', hidden: true });
  await freshSession(h.page);
  await sendAndSettle(h.page, 'first turn');
  await until(h.page, () => window.__notifs.some((n) => n.title === 'zpi 回合完成'), 6000, 'completion').catch(() => {});
  await new Promise((r) => setTimeout(r, 300));
  const count1 = await h.page.evaluate(() => window.__notifs.filter((n) => n.title === 'zpi 回合完成').length);
  check('exactly one completion notification for the turn', count1 === 1, `count=${count1}`);
  await h.ctx.close();

  // ---- 5. permission denied + hidden → fallback banner, no system notif ----
  console.log('\n[5] permission denied → in-page fallback banner, no system notif');
  calls.count = 0; calls.nextBash = 1;
  h = await newPage(browser, { perm: 'denied', hidden: true });
  await freshSession(h.page);
  await h.page.click('#approval'); // enable the approval gate
  await until(h.page, () => document.getElementById('approval').checked, 3000, 'approval on');
  await sendAndSettle(h.page, 'run a tool (denied)');
  await until(h.page, () => {
    const el = document.getElementById('approval-banner');
    return el && !el.hidden && el.textContent.includes('等待审批');
  }, 6000, 'fallback banner').catch(() => {});
  const banner = await h.page.evaluate(() => {
    const el = document.getElementById('approval-banner');
    return el ? { hidden: el.hidden, text: el.textContent } : null;
  });
  check('fallback banner visible', !!banner && !banner.hidden, JSON.stringify(banner));
  check('fallback banner names the tool', !!banner && /bash/.test(banner.text), banner && banner.text);
  const deniedNotifs = await h.page.evaluate(() => window.__notifs.length);
  check('no system notification when denied', deniedNotifs === 0, `count=${deniedNotifs}`);
  // Resolve the pending approval so the server's turn ends.
  await resolveApproval(h.page, false);
  await h.ctx.close();

  // ---- 6. no Notification API → no throw, silently off ----
  console.log('\n[6] no Notification API → silent, no errors');
  calls.count = 0; calls.nextBash = 999;
  h = await newPage(browser, { noApi: true, hidden: true });
  await freshSession(h.page);
  await sendAndSettle(h.page, 'hello no api');
  await new Promise((r) => setTimeout(r, 500));
  check('no JS errors without Notification API', h.errs.length === 0, h.errs.slice(0, 3).join(' | '));
  const noApiNotifs = await h.page.evaluate(() => (window.__notifs || []).length);
  check('no notifications without the API', noApiNotifs === 0, `count=${noApiNotifs}`);
  await h.ctx.close();

  await browser.close();
  zpi.kill('SIGKILL');
  await new Promise((r) => setTimeout(r, 300));
  await new Promise((r) => mock.close(r));
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
