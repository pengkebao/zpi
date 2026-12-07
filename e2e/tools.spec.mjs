// e2e/tools.spec.mjs — tool blocks: order, running/finished state, expand
// persistence across a session switch. Mocked SSE + RPC; real zpi serves
// the embedded front-end.
//
// Run: node e2e/tools.spec.mjs

import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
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

const PORT = 18494;
const TOKEN = '0123456789abcdef0123456789abcdef';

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

async function run() {
  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const ZPI_PORT = PORT + 1;
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(ZPI_PORT), '-m', 'GLM/glm-5.3-flash', '--thinking', 'off'], {
    cwd: root, env: { ...process.env, ZPI_GUI_TOKEN: TOKEN }, stdio: ['ignore', 'pipe', 'pipe'],
  });
  await new Promise((r) => setTimeout(r, 1500));

  const http = (await import('node:http')).default;
  const rpcPosts = [];
  let currentPath = null;
  let sseQueue = [], sseWaiter = null, sseRes = null;
  const writeSse = (ev) => { if (sseRes) sseRes.write(`data: ${JSON.stringify(ev)}\n\n`); };
  const sendSse = (ev) => { if (sseWaiter) { const w = sseWaiter; sseWaiter = null; w(ev); } else sseQueue.push(ev); };

  // Two fake sessions for the switch test.
  const sessions = [
    { id: 'aaa', path: '/x/sessions/a.jsonl', name: null, firstMessage: 'first session', messageCount: 2, timestamp: '2026-01-02T03:04:05Z' },
    { id: 'bbb', path: '/x/sessions/b.jsonl', name: null, firstMessage: 'second session', messageCount: 2, timestamp: '2026-01-03T03:04:05Z' },
  ];
  const historyBySession = {
    aaa: [
      { role: 'user', blocks: [{ type: 'text', text: 'run two tools' }] },
      { role: 'assistant', blocks: [
        { type: 'toolCall', id: 'call_1', name: 'bash', arguments: { command: 'echo one' } },
        { type: 'toolCall', id: 'call_2', name: 'read', arguments: { path: 'b.txt' } },
        { type: 'text', text: 'done' },
      ] },
      { role: 'tool', blocks: [{ type: 'toolResult', toolCallId: 'call_1', content: 'one', isError: false }] },
      { role: 'tool', blocks: [{ type: 'toolResult', toolCallId: 'call_2', content: 'file b', isError: false }] },
    ],
    bbb: [
      { role: 'user', blocks: [{ type: 'text', text: 'other' }] },
      { role: 'assistant', blocks: [{ type: 'text', text: 'other reply' }] },
    ],
  };

  const mock = http.createServer((req, res) => {
    const u = new URL(req.url, `http://127.0.0.1:${PORT}`);
    if (u.pathname === '/api/events') {
      if (sseRes) { res.writeHead(500); res.end(); return; }
      sseRes = res;
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
      res.write('retry: 1000\n\n');
      (async () => { for (;;) { const ev = sseQueue.length ? sseQueue.shift() : await new Promise((r) => (sseWaiter = r)); res.write(`data: ${JSON.stringify(ev)}\n\n`); await new Promise((r) => setTimeout(r, 25)); } })().catch(() => {});
      req.on('close', () => { sseRes = null; });
      return;
    }
    if (u.pathname === '/api/rpc') {
      let b = '';
      req.on('data', (d) => (b += d));
      req.on('end', () => {
        const body = JSON.parse(b || '{}');
        rpcPosts.push(body);
        let reply;
        if (body.type === 'get_state') reply = { type: 'response', id: body.id, command: 'get_state', success: true, data: { sessionId: null, model: 'GLM/glm-5.3-flash', models: [{ provider: 'GLM', id: 'glm-5.3-flash' }], thinkingLevels: ['off'] } };
        else if (body.type === 'list_sessions') reply = { type: 'response', id: body.id, command: 'list_sessions', success: true, data: { sessions } };
        else if (body.type === 'switch_session') {
          currentPath = body.name;
          reply = { type: 'response', id: body.id, command: 'switch_session', success: true };
        }
        else if (body.type === 'get_messages') {
          const cur = sessions.find((x) => x.path === currentPath);
          const msgs = cur ? historyBySession[cur.id] : [];
          reply = { type: 'response', id: body.id, command: 'get_messages', success: true, data: { messages: msgs } };
        }
        else reply = { type: 'response', id: body.id, command: body.type, success: true, data: {} };
        res.writeHead(202, { 'content-type': 'application/json' });
        res.end();
        writeSse(reply);
      });
      return;
    }
    if (u.pathname === '/api/health') { res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify({ ok: true, version: '0.1.0', remote: false, tls: false })); return; }
    const pheaders = { ...req.headers, host: `127.0.0.1:${ZPI_PORT}` };
    const proxy = http.request(`http://127.0.0.1:${ZPI_PORT}${req.url}`, { method: req.method, headers: pheaders }, (pr) => {
      const h = { ...pr.headers };
      if (h.location) h.location = h.location.replace(`127.0.0.1:${ZPI_PORT}`, `127.0.0.1:${PORT}`);
      res.writeHead(pr.statusCode, h);
      pr.pipe(res);
    });
    proxy.on('error', () => { res.writeHead(502); res.end(); });
    req.pipe(proxy);
  });
  await new Promise((r) => mock.listen(PORT, r));

  const page_ctx = await browser.newContext();
  await page_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const page = await page_ctx.newPage();
  const consoleErrors = [];
  page.on('console', (m) => { if (m.type() === 'error') consoleErrors.push(m.text()); });
  page.on('pageerror', (e) => consoleErrors.push(String(e)));
  await page.goto(`http://127.0.0.1:${PORT}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'connected');

  // ---- session A: two tool blocks in order, both finished ----
  console.log('\n[1] two tool blocks: order + finished state');
  await until(page, () => document.querySelectorAll('.sess').length >= 1, 5000, 'session list');
  const sess = await page.$$('.sess');
  await sess[0].click();
  await until(page, () => document.querySelectorAll('.tool').length >= 2, 5000, '2 tool blocks');
  const tools = await page.evaluate(() => [...document.querySelectorAll('.tool')].map((t) => ({
    name: t.querySelector('.name').textContent,
    st: t.querySelector('.st').textContent,
    cls: t.className,
  })));
  check('two tool blocks rendered', tools.length === 2, JSON.stringify(tools));
  check('in time order (bash then read)', tools[0].name === 'bash' && tools[1].name === 'read', JSON.stringify(tools.map((t) => t.name)));
  check('both finished (✓, no running class)', tools.every((t) => t.st === '✓' && !t.cls.includes('running')), JSON.stringify(tools));

  // ---- expand first tool; switch to B and back; expansion persists ----
  console.log('\n[2] expand persists across a session switch');
  await page.evaluate(() => document.querySelectorAll('.tool .tool-head')[0].click());
  await until(page, () => { const b = document.querySelectorAll('.tool .tool-body'); return b.length && !b[0].hidden; }, 3000, 'expanded');
  const bodyVisible = await page.evaluate(() => { const b = document.querySelectorAll('.tool .tool-body'); return b.length > 0 && !b[0].hidden; });
  check('first tool expanded', bodyVisible);
  const sess2 = await page.$$('.sess');
  await sess2[1].click();
  await until(page, () => document.querySelectorAll('.tool').length === 0, 5000, 'session B has no tools');
  check('switched to session B (no tools)', true);
  const sess3 = await page.$$('.sess');
  await sess3[0].click();
  await until(page, () => document.querySelectorAll('.tool').length >= 2, 5000, 'back to A');
  const stillOpen = await page.evaluate(() => { const b = document.querySelectorAll('.tool .tool-body'); return b.length > 0 && !b[0].hidden; });
  check('expansion persisted after switching back', stillOpen);

  // ---- running state: live toolcall_start → spinner, then toolResult → done ----
  console.log('\n[3] live tool block: running → finished');
  await page.fill('#input', 'live tool');
  await page.keyboard.press('Enter');
  sendSse({ type: 'agent_start' });
  sendSse({ type: 'message_start', message: { role: 'assistant' } });
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'toolcall_start', id: 'call_live', toolName: 'bash' } });
  await until(page, () => { const t = [...document.querySelectorAll('.tool')].find((x) => x.querySelector('.name')?.textContent === 'bash' && x.classList.contains('running')); return !!t; }, 4000, 'running tool');
  const running = await page.evaluate(() => { const t = [...document.querySelectorAll('.tool')].find((x) => x.classList.contains('running')); return t ? { st: t.querySelector('.st').textContent, spin: !!t.querySelector('.st .spin, .spin') } : null; });
  check('running tool shows spinner', running && running.st === '⟳', JSON.stringify(running));
  sendSse({ type: 'message_end', message: { role: 'toolResult', toolCallId: 'call_live', content: 'live out', isError: false } });
  sendSse({ type: 'agent_settled', aborted: false });
  await until(page, () => { const t = [...document.querySelectorAll('.tool')].filter((x) => x.classList.contains('running')); return t.length === 0; }, 4000, 'tool finished');
  const liveDone = await page.evaluate(() => { const t = [...document.querySelectorAll('.tool')].reverse().find((x) => x.querySelector('.name')?.textContent === 'bash'); return t ? t.querySelector('.st').textContent : null; });
  check('live tool finished (✓)', liveDone === '✓', `st=${liveDone}`);

  const errs = consoleErrors.filter((t) => !t.includes('favicon'));
  check('no console errors', errs.length === 0, errs.slice(0, 3).join(' | '));

  await browser.close();
  zpi.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 500));
  zpi.kill('SIGKILL');
  await new Promise((r) => mock.close(r));
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
