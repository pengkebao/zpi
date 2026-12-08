// e2e/chat.spec.mjs — GUI conversation paths with a fully mocked SSE stream.
//
// Runs the real `zpi gui` binary (no provider calls: /api/events and
// /api/rpc are intercepted by Playwright route handlers). Three paths:
//   1. three SSE text chunks → assistant text assembled incrementally
//      (MutationObserver counts characterData appends, not one replacement)
//   2. abort mid-stream → RPC {type:"abort"} sent, "已中断" flag shown
//   3. prompt RPC failure → red error block + 重试; retry re-sends
//
// Run: node e2e/chat.spec.mjs
//   (needs zig-out/bin/zpi; uses a local or MCP-installed Playwright and a
//   Playwright-managed or system Chromium)

import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { Readable } from 'node:stream';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.join(here, '..');
const require = createRequire(import.meta.url);

// The repo is zero-dependency; Playwright is a dev-only tool. Prefer a local
// install, then the MCP server's copy.
function loadPlaywright() {
  const candidates = [
    'playwright',
    path.join(process.env.HOME, '.hermes/node/lib/node_modules/@playwright/mcp/node_modules/playwright'),
  ];
  for (const c of candidates) {
    try { return require(c); } catch {}
  }
  throw new Error('playwright not found (npm i -D playwright, or install @playwright/mcp)');
}

const ZPI = process.env.ZPI_BIN || path.join(root, 'zig-out', 'bin', 'zpi');
if (!existsSync(ZPI)) { console.error(`zpi binary not found: ${ZPI} (run: zig build)`); process.exit(2); }

const PORT = 18492;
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
  try {
    await pw.chromium.launch({ ...launchOpts, timeout: 3000 });
  } catch {
    launchOpts.channel = 'chrome'; // fall back to the system install
  }
  const browser = await pw.chromium.launch(launchOpts);

  // ---- mock backend ------------------------------------------------------
  // The page talks to a scripted HTTP server: /api/events is a scripted SSE
  // stream, /api/rpc is scripted per command. Everything else (the page, the
  // JS, the CSS) is proxied to the real zpi server, so the embedded front-end
  // under test is the actual binary's.
  const ZPI_PORT = PORT + 1;
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(ZPI_PORT), '-m', 'GLM/glm-5.3-flash', '--thinking', 'off'], {
    cwd: root, env: { ...process.env, ZPI_GUI_TOKEN: TOKEN }, stdio: ['ignore', 'pipe', 'pipe'],
  });
  let zpiLog = '';
  zpi.stdout.on('data', (d) => (zpiLog += d));
  zpi.stderr.on('data', (d) => (zpiLog += d));
  await new Promise((r) => setTimeout(r, 1500));

  const http = (await import('node:http')).default;
  const rpcPosts = [];
  let promptReply = { type: 'response', command: 'prompt', success: true };
  let historyReady = false; // scenario [5] serves a long history once true
  let sseQueue = [];
  let sseWaiter = null;
  let sseRes = null; // the live SSE response (for delivering RPC replies)
  const writeSse = (ev) => { if (sseRes) sseRes.write(`data: ${JSON.stringify(ev)}\n\n`); };
  const sendSse = (ev) => {
    if (sseWaiter) { const w = sseWaiter; sseWaiter = null; w(ev); }
    else sseQueue.push(ev);
  };
  const mock = http.createServer((req, res) => {
    const u = new URL(req.url, `http://127.0.0.1:${PORT}`);
    if (u.pathname === '/api/events') {
      if (sseRes) { res.writeHead(500); res.end(); return; } // one stream only
      sseRes = res;
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
      res.write('retry: 1000\n\n');
      const pump = async () => {
        for (;;) {
          const ev = sseQueue.length ? sseQueue.shift() : await new Promise((r) => (sseWaiter = r));
          res.write(`data: ${JSON.stringify(ev)}\n\n`);
          await new Promise((r) => setTimeout(r, 30));
        }
      };
      pump().catch(() => {});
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
        if (body.type === 'prompt') reply = { ...promptReply, id: body.id };
        else if (body.type === 'get_state') reply = { type: 'response', id: body.id, command: 'get_state', success: true, data: { sessionId: null, model: 'GLM/glm-5.3-flash', models: [{ provider: 'GLM', id: 'glm-5.3-flash' }], thinkingLevels: [] } };
        else if (body.type === 'list_sessions') reply = { type: 'response', id: body.id, command: 'list_sessions', success: true, data: { sessions: historyReady ? [{ id: 'long1', path: '/tmp/long1.jsonl', name: 'long history', messageCount: 80, timestamp: '2026-12-08T10:00:00Z' }] : [] } };
        else if (body.type === 'list_projects') reply = { type: 'response', id: body.id, command: 'list_projects', success: true, data: { projects: historyReady ? [{ cwd: '/proj', name: 'proj', sessions: [{ id: 'long1', path: '/tmp/long1.jsonl', name: 'long history', messageCount: 80, timestamp: '2026-12-08T10:00:00Z' }] }] : [] } };
        else if (body.type === 'switch_session') reply = { type: 'response', id: body.id, command: 'switch_session', success: true };
        else if (body.type === 'get_messages') {
          // Empty during the streaming scenarios (so boot's auto-select is a
          // no-op); scenario [5] flips `historyReady` to serve a long history.
          const messages = [];
          if (!historyReady) { res.writeHead(202, { 'content-type': 'application/json' }); res.end(); writeSse({ type: 'response', id: body.id, command: 'get_messages', success: true, data: { messages } }); return; }
          for (let i = 1; i <= 40; i++) {
            messages.push({ role: 'user', blocks: [{ type: 'text', text: `question ${i}` }] });
            messages.push({ role: 'assistant', blocks: [{ type: 'text', text: `answer ${i} ` + 'lorem ipsum dolor sit amet '.repeat(3) }] });
          }
          messages.push({ role: 'user', blocks: [{ type: 'text', text: 'THE LATEST MESSAGE' }] });
          reply = { type: 'response', id: body.id, command: 'get_messages', success: true, data: { messages } };
        }
        else reply = { type: 'response', id: body.id, command: body.type, success: true, data: {} };
        res.writeHead(202, { 'content-type': 'application/json' });
        res.end();
        writeSse(reply); // the page resolves pending RPCs from the stream
      });
      return;
    }
    if (u.pathname === '/api/health') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, version: '0.1.0', remote: false, tls: false }));
      return;
    }
    // Proxy static assets to the real server.
    // Host must name the real server: its anti-rebinding check pins Host to
    // the port it bound, and the cookie is scoped to that host.
    const pheaders = { ...req.headers, host: `127.0.0.1:${ZPI_PORT}` };
    const proxy = http.request(`http://127.0.0.1:${ZPI_PORT}${req.url}`, { method: req.method, headers: pheaders }, (pr) => {
      // Forward ALL headers: the ?token= exchange is a 303 that carries the
      // Location + Set-Cookie, and the page depends on both. Rewrite the
      // Location to point back at THIS server (the real one names its own
      // port), so the whole session stays on the mock.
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
  check('boot: connected (SSE onopen before init RPCs)', true);

  // ============ path 1: three chunks → incremental assembly ============
  console.log('\n[1] streaming: 3 chunks, per-token appends');
  await page.evaluate(() => {
    // Streaming appends replace the last node's textContent — a childList
    // mutation per token, not one final replacement.
    window.__charAppends = 0;
    const t = document.getElementById('transcript');
    window.__mo = new MutationObserver((muts) => {
      for (const m of muts) if (m.type === 'childList' && m.target.closest('.msg.assistant')) window.__charAppends++;
    });
    window.__mo.observe(t, { childList: true, subtree: true });
  });

  await page.fill('#input', 'hello stream');
  const t0 = Date.now();
  await page.keyboard.press('Enter');
  await until(page, () => document.querySelectorAll('.msg.user').length >= 1, 3000, 'user msg');
  check('user message rendered after Enter (≤50ms target; Playwright overhead adds ms)', Date.now() - t0 < 500, `took ${Date.now() - t0}ms`);

  sendSse({ type: 'agent_start' });
  sendSse({ type: 'message_start', message: { role: 'assistant' } });
  await new Promise((r) => setTimeout(r, 150));
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'text_delta', delta: 'Hel' } });
  await new Promise((r) => setTimeout(r, 150));
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'text_delta', delta: 'lo ' } });
  await new Promise((r) => setTimeout(r, 150));
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'text_delta', delta: 'world' } });
  await until(page, () => document.querySelector('.msg.assistant .body')?.textContent === 'Hello world', 3000, '3 chunks assembled');
  const appends = await page.evaluate(() => window.__charAppends);
  check('three chunks assembled', true);
  check('per-token appends (≥3 incremental updates, no single replacement)', appends >= 3, `appends=${appends}`);

  sendSse({ type: 'message_end', message: { role: 'assistant', content: [{ type: 'text', text: 'Hello world' }], stopReason: 'stop' } });
  sendSse({ type: 'agent_settled', aborted: false });
  await until(page, () => !document.querySelector('.cursor'), 3000, 'streaming ended');
  check('streaming ended after agent_settled', true);

  // ============ path 2: abort mid-stream ============
  console.log('\n[2] abort mid-stream');
  await page.fill('#input', 'long task');
  await page.keyboard.press('Enter');
  await until(page, () => document.querySelectorAll('.msg.user').length >= 2, 3000, '2nd user msg');
  sendSse({ type: 'agent_start' });
  sendSse({ type: 'message_start', message: { role: 'assistant' } });
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'text_delta', delta: 'partial answer…' } });
  await until(page, () => document.querySelector('.send')?.classList.contains('stop'), 3000, 'stop button');
  const ab0 = Date.now();
  await page.click('#send');
  const t_ab = Date.now();
  while (!rpcPosts.some((p) => p.type === 'abort')) {
    if (Date.now() - t_ab > 3000) throw new Error('timeout: abort RPC sent');
    await new Promise((r) => setTimeout(r, 50));
  }
  check('abort RPC sent after click', Date.now() - ab0 < 1500, `took ${Date.now() - ab0}ms (Playwright click overhead)`);
  sendSse({ type: 'agent_settled', aborted: true });
  await until(page, () => { const f = document.querySelector('.flag-aborted:not([hidden])'); return !!f; }, 3000, '已中断 flag');
  check('已中断 flag shown after agent_settled{aborted:true}', true);

  // ============ path 3: provider error → red block + retry ============
  console.log('\n[3] prompt failure → error block + retry');
  promptReply = { type: 'response', command: 'prompt', success: false, error: 'provider 500: upstream unavailable' };
  await page.fill('#input', 'will fail');
  await page.keyboard.press('Enter');
  await until(page, () => document.querySelector('.msg.error .t')?.textContent?.includes('provider 500'), 3000, 'error block');
  check('red error block shows the failure text', true);
  const retryBtn = await page.$('.msg.error button');
  check('重试 button present', !!retryBtn);
  const before = rpcPosts.filter((p) => p.type === 'prompt').length;
  promptReply = { type: 'response', command: 'prompt', success: true };
  await retryBtn.click();
  const t_rr = Date.now();
  while (rpcPosts.filter((p) => p.type === 'prompt').length <= before) {
    if (Date.now() - t_rr > 3000) throw new Error('timeout: retry re-sent');
    await new Promise((r) => setTimeout(r, 50));
  }
  const retried = rpcPosts.filter((p) => p.type === 'prompt').pop();
  check('retry re-sends the original prompt', retried.message === 'will fail', `got: ${retried.message}`);

  // ============ path 4: thinking renders ABOVE the reply ============
  console.log('\n[4] thinking block order');
  promptReply = { type: 'response', command: 'prompt', success: true };
  await page.fill('#input', 'think then answer');
  await page.keyboard.press('Enter');
  await until(page, () => document.querySelectorAll('.msg.user').length >= 4, 3000, '4th user msg');
  sendSse({ type: 'agent_start' });
  sendSse({ type: 'message_start', message: { role: 'assistant' } });
  // Word-by-word deltas: every delta must land in the SAME thinking block
  // (a fresh block per delta = one word per line, the bug this guards).
  for (const w of ['pondering', 'deeply', 'about', 'this…']) {
    sendSse({ type: 'message_update', assistantMessageEvent: { type: 'thinking_delta', delta: w + ' ' } });
    await new Promise((r) => setTimeout(r, 100));
  }
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'text_delta', delta: 'answer after thought' } });
  await until(page, () => {
    const a = [...document.querySelectorAll('.msg.assistant .body')].pop();
    return a?.textContent === 'answer after thought';
  }, 3000, 'reply rendered');
  sendSse({ type: 'message_end', message: { role: 'assistant', content: [{ type: 'thinking', thinking: 'pondering deeply about this…' }, { type: 'text', text: 'answer after thought' }], stopReason: 'stop' } });
  sendSse({ type: 'agent_settled', aborted: false });
  await until(page, () => !document.querySelector('.cursor'), 3000, 'streaming ended [4]');
  const order = await page.evaluate(() => {
    const t = document.getElementById('transcript');
    const kids = [...t.children];
    const thinks = kids.filter((k) => k.classList.contains('thinking'));
    const lastThink = thinks[thinks.length - 1];
    const asst = [...t.querySelectorAll('.msg.assistant')].pop();
    return {
      nThink: thinks.length,
      thinkIdx: kids.indexOf(lastThink),
      asstIdx: kids.indexOf(asst),
      thinkText: lastThink?.querySelector('.body')?.textContent || '',
      thinkOpen: lastThink?.open,
    };
  });
  check('exactly ONE thinking block for the whole stream', order.nThink === 1, JSON.stringify(order));
  check('all 4 word-deltas accumulated in it', order.thinkText.includes('pondering deeply about this'), JSON.stringify(order));
  check('thinking renders BEFORE the reply', order.thinkIdx < order.asstIdx, JSON.stringify(order));
  check('thinking auto-closed after the turn', order.thinkOpen === false, JSON.stringify(order));

  // ============ [5] switching to a session lands on the NEWEST message ============
  console.log('\n[5] history load → scroll to the latest');
  historyReady = true;
  // The sidebar was rendered empty at boot; re-fetch the lists so the
  // session shows up (what a reload would do), then expand and click it.
  await page.evaluate(() => Promise.all([fetch('/api/rpc', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ type: 'list_sessions', id: 'r1' }) }), fetch('/api/rpc', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ type: 'list_projects', id: 'r2' }) })]));
  await until(page, () => document.querySelectorAll('.proj').length > 0, 3000, 'project listed');
  // Projects render collapsed (no current session to auto-expand): open it.
  if ((await page.locator('.proj.open').count()) === 0) await page.locator('#side-left button.toggle').first().click();
  await until(page, () => document.querySelectorAll('.sess').length > 0, 3000, 'session listed');
  await page.waitForTimeout(200);
  await page.locator('.sess .sess-main').first().click();
  // Let the (mock) history arrive and the late layout settle.
  await until(page, () => [...document.querySelectorAll('.msg.user')].some((m) => m.textContent.includes('THE LATEST')), 4000, 'history rendered');
  await page.waitForTimeout(700);
  const sc = await page.evaluate(() => {
    const t = document.getElementById('transcript');
    const kids = [...t.children];
    const last = kids[kids.length - 1];
    const r = last?.getBoundingClientRect(); const tr = t.getBoundingClientRect();
    return { top: t.scrollTop, max: t.scrollHeight - t.clientHeight, atTop: t.scrollTop < 4, clientH: t.clientHeight, scrollH: t.scrollHeight, lastTag: last?.className, lastBottom: r ? Math.round(r.bottom - tr.top) : null, nKids: kids.length, padBottom: getComputedStyle(t).paddingBottom };
  });
  check('history is taller than the viewport', sc.max > 400, `max=${sc.max}`);
  check('after switching, the transcript is at the BOTTOM (not the top)', !sc.atTop && sc.max - sc.top < 2, `top=${sc.top} max=${sc.max}`);
  const latestVisible = await page.evaluate(() => { const t = document.getElementById('transcript').getBoundingClientRect(); const m = [...document.querySelectorAll('.msg.user')].find((x) => x.textContent.includes('THE LATEST')); const r = m.getBoundingClientRect(); return r.top >= t.top - 1 && r.bottom <= t.bottom + 1; });
  check('the newest message is on screen', latestVisible);

  // ============ [6] "工作中 x s" indicator while a turn runs ============
  console.log('\n[6] working indicator');
  const wi = page.locator('#working-indicator');
  check('hidden while idle', !(await wi.isVisible()));
  await page.fill('#input', 'hello work');
  await page.keyboard.press('Enter');
  sendSse({ type: 'agent_start' });
  await until(page, () => !document.getElementById('working-indicator').hidden, 2000, 'indicator shown');
  check('shown on agent_start', true);
  const wiText = (await wi.textContent()).replace(/\s+/g, ' ').trim();
  check('reads 工作中 + a timer', /工作中\s*\d+[ms]/.test(wiText), wiText);
  check('has a spinner glyph', !!(await wi.locator('.spin').count()));
  await page.waitForTimeout(1200);
  const wiText2 = (await wi.textContent()).replace(/\s+/g, ' ').trim();
  const secs = (txt) => { const m = /工作中\s*(\d+)s/.exec(txt); return m ? +m[1] : -1; };
  check('timer advances while the turn runs', secs(wiText2) >= secs(wiText) + 1 && secs(wiText2) >= 1, `${wiText} → ${wiText2}`);
  sendSse({ type: 'message_start', message: { role: 'assistant' } });
  sendSse({ type: 'message_update', assistantMessageEvent: { type: 'text_delta', delta: 'done' } });
  sendSse({ type: 'message_end', message: { role: 'assistant', content: [{ type: 'text', text: 'done' }], stopReason: 'stop' } });
  sendSse({ type: 'agent_settled', aborted: false });
  await until(page, () => document.getElementById('working-indicator').hidden, 2000, 'indicator hidden');
  check('hidden on agent_settled', true);

  // ============ [7] one content column: assistant / tool / thinking / user text share a left edge ============
  console.log('\n[7] content column alignment');
  const col = await page.evaluate(() => {
    const left = (sel, pad) => { const e = document.querySelector(sel); if (!e) return null; return Math.round(e.getBoundingClientRect().left + (pad ? parseFloat(getComputedStyle(e).paddingLeft) : 0)); };
    const width = (sel) => { const e = document.querySelector(sel); return e ? Math.round(e.getBoundingClientRect().width) : null; };
    const t = document.getElementById('transcript');
    return { transcript: Math.round(t.getBoundingClientRect().width), assistant: left('.msg.assistant', true), user: left('.msg.user', true), assistantW: width('.msg.assistant'), toolW: width('.tool'), cw: getComputedStyle(document.documentElement).getPropertyValue('--content-w').trim() };
  });
  check('--content-w is not in ch (ch differs per font → misaligned blocks)', !col.cw.includes('ch'), col.cw);
  check('assistant text and user text start at the same x', col.assistant !== null && col.assistant === col.user, JSON.stringify(col));
  // On this viewport the column is wider than the cap would be, so content
  // fills the chat area instead of a fixed 72ch strip (~600px) in a corner.
  check('content column uses the chat width (old fixed 72ch ≈ 600px is gone)', col.assistantW >= col.transcript - 60, `assistant ${col.assistantW}px of ${col.transcript}px`);
  check('assistant and tool blocks are the same width', col.toolW === null || Math.abs(col.toolW - col.assistantW) <= 2, `tool ${col.toolW} vs assistant ${col.assistantW}`);

  // ============ console ============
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
