// e2e/skills-compact.spec.mjs — two GUI fixes verified end to end on the
// real embedded front-end (mock backend, real static assets):
//
//   1. `/skill:name` palette: typing "/" lists the skills from
//      get_commands (/skill:<name> + desc), narrowing with the query, and
//      picking one fills "/skill:<name> ". (Expansion itself is server-side:
//      Rpc cmdPrompt → skills.expandCommand.)
//   2. Manual compaction feedback: the ≡ button shows a busy state while
//      compaction_start … compaction_end are in flight, the outcome is a
//      system line (tokens before, or "too little to compact"), and the
//      transcript is re-synced afterwards. Never a silent success.
//
// Run: node e2e/skills-compact.spec.mjs

import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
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

const PORT = 18561;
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
    launchOpts.channel = 'chrome';
  }
  const browser = await pw.chromium.launch(launchOpts);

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
  let sseQueue = [];
  let sseWaiter = null;
  let sseRes = null;
  const writeSse = (ev) => { if (sseRes) sseRes.write(`data: ${JSON.stringify(ev)}\n\n`); };
  const sendSse = (ev) => {
    if (sseWaiter) { const w = sseWaiter; sseWaiter = null; w(ev); }
    else sseQueue.push(ev);
  };
  const SKILLS = [
    { name: '/skill:docx', desc: 'Use when creating or editing .docx documents' },
    { name: '/skill:pdf', desc: 'Use when tasks involve reading or creating PDF files' },
    { name: '/skill:pptx', desc: 'Use any time a .pptx file is involved' },
  ];
  const mock = http.createServer((req, res) => {
    const u = new URL(req.url, `http://127.0.0.1:${PORT}`);
    if (u.pathname === '/api/events') {
      if (sseRes) { res.writeHead(500); res.end(); return; }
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
        if (body.type === 'get_state') reply = { type: 'response', id: body.id, command: 'get_state', success: true, data: { sessionId: 's1', sessionFile: '/tmp/s1.jsonl', model: 'GLM/glm-5.3-flash', models: [{ provider: 'GLM', id: 'glm-5.3-flash' }], thinkingLevels: [], lock: 'acquired' } };
        else if (body.type === 'list_sessions') reply = { type: 'response', id: body.id, command: 'list_sessions', success: true, data: { sessions: [] } };
        else if (body.type === 'list_projects') reply = { type: 'response', id: body.id, command: 'list_projects', success: true, data: { projects: [] } };
        else if (body.type === 'get_commands') reply = { type: 'response', id: body.id, command: 'get_commands', success: true, data: { commands: [{ name: '/model' }, { name: '/compact' }, ...SKILLS] } };
        else if (body.type === 'get_messages') reply = { type: 'response', id: body.id, command: 'get_messages', success: true, data: { messages: [{ role: 'user', blocks: [{ type: 'text', text: '(summary) earlier conversation…' }] }] } };
        else if (body.type === 'prompt') {
          // The server expands /skill:name; the mock just echoes what it got.
          reply = { type: 'response', id: body.id, command: 'prompt', success: !body.message.startsWith('/skill:unknown'), error: body.message.startsWith('/skill:unknown') ? 'unknown skill: unknown' : undefined };
        } else reply = { type: 'response', id: body.id, command: body.type, success: true, data: {} };
        res.writeHead(202, { 'content-type': 'application/json' });
        res.end();
        writeSse(reply);
      });
      return;
    }
    if (u.pathname === '/api/health') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, version: '0.2.0', remote: false, tls: false }));
      return;
    }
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
  check('boot: connected', true);

  // ============ 1. /skill palette ============
  console.log('\n[1] "/" opens the skill palette');
  await page.fill('#input', '/');
  let items = await until(page, () => {
    const p = document.getElementById('cmd-palette');
    if (!p || p.hidden) return null;
    const names = [...p.querySelectorAll('.n')].map((n) => n.textContent);
    return names.length ? names : null;
  }, 3000, 'palette open');
  check('"/" lists every skill from get_commands', JSON.stringify(items) === JSON.stringify(SKILLS.map((s) => s.name)), JSON.stringify(items));
  check('first item selected', await page.evaluate(() => document.querySelector('#cmd-palette .cmd')?.classList.contains('sel')));

  await page.fill('#input', '/pd');
  items = await until(page, () => {
    const p = document.getElementById('cmd-palette');
    const names = p && !p.hidden ? [...p.querySelectorAll('.n')].map((n) => n.textContent) : [];
    return names.length === 1 ? names : null;
  }, 3000, 'narrowed');
  check('"/pd" narrows to /skill:pdf', items[0] === '/skill:pdf', JSON.stringify(items));
  const descShown = await page.evaluate(() => document.querySelector('#cmd-palette .d')?.textContent);
  check('description shown next to the name', descShown === SKILLS[1].desc, descShown);

  await page.keyboard.press('Enter');
  const filled = await page.inputValue('#input');
  check('Enter fills "/skill:pdf " (trailing space for args)', filled === '/skill:pdf ', JSON.stringify(filled));
  check('palette closes after pick', await page.evaluate(() => document.getElementById('cmd-palette').hidden));

  await page.fill('#input', 'plain text');
  check('non-"/" input closes the palette', await page.evaluate(() => document.getElementById('cmd-palette').hidden));

  await page.fill('#input', '/zzz');
  await new Promise((r) => setTimeout(r, 200));
  check('no match → palette hidden (user keeps typing a normal message)', await page.evaluate(() => document.getElementById('cmd-palette').hidden));

  // ============ 2. compaction feedback ============
  console.log('\n[2] compact button: busy state + outcome line');
  const sysLines = () => page.evaluate(() => [...document.querySelectorAll('.msg.system')].map((e) => e.textContent.trim()));
  const before = (await sysLines()).length;

  await page.click('#compact');
  const compactId = await until(page, () => null, 1, 'x').catch(() => null) ?? await (async () => {
    const t0 = Date.now();
    while (Date.now() - t0 < 2000) {
      const p = rpcPosts.filter((x) => x.type === 'compact').pop();
      if (p) return p.id;
      await new Promise((r) => setTimeout(r, 50));
    }
    return null;
  })();
  check('compact RPC posted', !!compactId);

  // Server-side the summary is an LLM round-trip; the button must reflect it.
  sendSse({ type: 'compaction_start', reason: 'manual' });
  await until(page, () => document.getElementById('compact').disabled, 2000, 'button disabled');
  check('button disabled + aria-busy while compacting', await page.evaluate(() => document.getElementById('compact').getAttribute('aria-busy') === 'true'));
  check('title says it is working', (await page.getAttribute('#compact', 'title')) === '正在压缩上下文…');

  sendSse({ type: 'compaction_end', reason: 'manual' });
  writeSse({ type: 'response', id: compactId, command: 'compact', success: true, data: { tokensBefore: 3529 } });
  await until(page, () => document.getElementById('compact') && !document.getElementById('compact').disabled, 3000, 'button re-enabled');
  check('button re-enabled on completion', true);
  const lines = await sysLines();
  check('outcome line shows tokens before', lines.some((l) => l.includes('已压缩上下文') && l.includes('3529')), lines.join(' | '));
  check('transcript re-synced after compaction (get_messages refetch)', rpcPosts.filter((p) => p.type === 'get_messages').length >= 1);

  // Nothing-to-compact must also be visible (was a silent success:true).
  const nBefore = rpcPosts.filter((p) => p.type === 'compact').length;
  await page.click('#compact');
  const id2 = await until(page, () => null, 1, 'x').catch(() => null) ?? await (async () => {
    const t0 = Date.now();
    while (Date.now() - t0 < 2000) {
      const ps = rpcPosts.filter((x) => x.type === 'compact');
      if (ps.length > nBefore) return ps.pop().id;
      await new Promise((r) => setTimeout(r, 50));
    }
    return null;
  })();
  writeSse({ type: 'response', id: id2, command: 'compact', success: true, data: {} });
  await until(page, () => [...document.querySelectorAll('.msg.system')].some((e) => e.textContent.includes('无需压缩')), 3000, 'too-little line');
  check('too little to compact → explained, not silent', true);

  check('no console errors', consoleErrors.length === 0, consoleErrors.join(' || '));

  await browser.close();
  mock.close();
  zpi.kill();
  console.log(`\n${passed} passed, ${failed} failed`);
  process.exit(failed ? 1 : 0);
}

run().catch((e) => { console.error(e); process.exit(1); });
