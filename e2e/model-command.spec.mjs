// e2e/model-command.spec.mjs — model selector (grouped), thinking-level
// filtering, toolbar action buttons (compact/clear), zero-model onboarding.
//
// Run: node e2e/model-command.spec.mjs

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

const PORT = 18496;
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

const MODELS = [
  { provider: 'GLM', id: 'glm-5.3-flash' },
  { provider: 'GLM', id: 'glm-5.3' },
  { provider: 'OpenAI', id: 'gpt-5.5' },
];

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
  let sseQueue = [], sseWaiter = null, sseRes = null;
  const writeSse = (ev) => { if (sseRes) sseRes.write(`data: ${JSON.stringify(ev)}\n\n`); };
  // Scripted model state: switching records the request and the NEXT
  // get_state reflects it.
  let stateModel = 'GLM/glm-5.3-flash';
  let stateReasoning = true; // glm-5.3-flash: reasoning model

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
        if (body.type === 'get_state') {
          reply = { type: 'response', id: body.id, command: 'get_state', success: true, data: {
            sessionId: null, model: stateModel,
          } };
        } else if (body.type === 'get_available_models') {
          reply = { type: 'response', id: body.id, command: 'get_available_models', success: true, data: { models: MODELS } };
        } else if (body.type === 'get_available_thinking_levels') {
          reply = { type: 'response', id: body.id, command: 'get_available_thinking_levels', success: true, data: { levels: stateReasoning ? ['off', 'low', 'medium', 'high', 'xhigh', 'max'] : ['off'] } };
        } else if (body.type === 'set_model') {
          // Resolve like the real Rpc.findModel: the GUI sends the select's
          // "provider/id" reference; a ref that names no model must FAIL (the
          // real backend used to compare the whole ref with the bare id and
          // rejected every web set_model — the dropdown showed the new model
          // while requests still went to the old one).
          const ref = String(body.modelId || '');
          const known = MODELS.map((m) => `${m.provider}/${m.id}`);
          const hit = known.includes(ref) ? ref : known.find((k) => k.endsWith('/' + ref));
          if (!hit) reply = { type: 'response', id: body.id, command: 'set_model', success: false, error: 'model not found: ' + ref };
          else {
            stateModel = hit; // the full ref, as get_state would report it resolved
            stateReasoning = hit !== 'OpenAI/gpt-5.5'; // test: gpt-5.5 = non-reasoning
            reply = { type: 'response', id: body.id, command: 'set_model', success: true, data: {} };
          }
        } else if (body.type === 'list_sessions') {
          reply = { type: 'response', id: body.id, command: 'list_sessions', success: true, data: { sessions: [] } };
        } else if (body.type === 'get_commands') {
          reply = { type: 'response', id: body.id, command: 'get_commands', success: true, data: { commands: [
            { name: 'help', description: '帮助' }, { name: 'clear', description: '清空显示' }, { name: 'new', description: '新会话' },
          ] } };
        } else if (body.type === 'new_session') {
          reply = { type: 'response', id: body.id, command: 'new_session', success: true, data: {} };
          writeSse({ type: 'session', id: 'new-1' });
        } else {
          reply = { type: 'response', id: body.id, command: body.type, success: true, data: {} };
        }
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

  // ---- model selector: grouped by provider ----
  console.log('\n[1] model selector grouped by provider');
  await until(page, () => document.querySelectorAll('#model optgroup').length > 0, 4000, 'models loaded');
  const groups = await page.evaluate(() => [...document.querySelectorAll('#model optgroup')].map((g) => ({
    label: g.label, options: [...g.querySelectorAll('option')].map((o) => o.value),
  })));
  check('grouped by provider (GLM, OpenAI)', groups.length === 2 && groups[0].label === 'GLM' && groups[1].label === 'OpenAI', JSON.stringify(groups));
  check('GLM group has both models', groups[0]?.options.includes('GLM/glm-5.3') && groups[0]?.options.includes('GLM/glm-5.3-flash'), JSON.stringify(groups[0]));

  // ---- switch model: request recorded, get_state confirms ----
  console.log('\n[2] switch model → set_model recorded, get_state confirms');
  await page.selectOption('#model', 'OpenAI/gpt-5.5');
  const t_sm = Date.now();
  while (!rpcPosts.some((p) => p.type === 'set_model' && p.modelId === 'OpenAI/gpt-5.5')) {
    if (Date.now() - t_sm > 4000) throw new Error('timeout: set_model sent');
    await new Promise((r) => setTimeout(r, 50));
  }
  const setReq = rpcPosts.find((p) => p.type === 'set_model');
  check('set_model request body carries modelId', setReq.modelId === 'OpenAI/gpt-5.5', JSON.stringify(setReq));
  await until(page, () => document.getElementById('model').value === 'OpenAI/gpt-5.5', 4000, 'selector updated');
  check('selector shows the new model (get_state confirmed)', true);

  // ---- thinking levels: non-reasoning model → single "off", disabled ----
  console.log('\n[3] thinking levels filtered per model');
  await until(page, () => { const s = document.getElementById('thinking'); return [...s.options].length === 1 && s.options[0].value === 'off'; }, 4000, 'levels filtered');
  const think = await page.evaluate(() => { const s = document.getElementById('thinking'); return { n: [...s.options].length, disabled: s.disabled }; });
  check('non-reasoning model: only "off" and disabled', think.n === 1 && think.disabled, JSON.stringify(think));
  // Switch back to a reasoning model: full ladder reappears, enabled.
  await page.selectOption('#model', 'GLM/glm-5.3');
  await until(page, () => { const s = document.getElementById('thinking'); return [...s.options].length > 1 && !s.disabled; }, 4000, 'ladder restored');
  const think2 = await page.evaluate(() => { const s = document.getElementById('thinking'); return { n: [...s.options].length, disabled: s.disabled, first: s.options[0].value }; });
  check('reasoning model: full ladder, enabled', think2.n > 1 && !think2.disabled && think2.first === 'off', JSON.stringify(think2));

  // ---- toolbar action buttons (replaced the / command palette) ----
  console.log('\n[4] toolbar action buttons (compact + ＋ 对话)');
  // The composer toolbar: compact, and "＋ 对话" (which replaced the old
  // "清空显示" ✕ — it only blanked the pane while the session stayed).
  const btns = await page.evaluate(() => ({
    compact: !!document.getElementById('compact'),
    newChat: !!document.getElementById('new-chat'),
    oldClear: !!document.getElementById('clear-view'),
  }));
  check('compact + new-chat buttons present (old clear-view gone)', btns.compact && btns.newChat && !btns.oldClear, JSON.stringify(btns));

  // A draft typed for the current conversation must not leak into the new one,
  // and the click must start a fresh session (new_session RPC, no cwd = the
  // process cwd / current project).
  await page.click('#input');
  await page.keyboard.type('draft for the old chat');
  const nNew = rpcPosts.filter((p) => p.type === 'new_session').length;
  await page.click('#new-chat');
  await until(page, () => document.getElementById('welcome') && !document.getElementById('welcome').hidden, 3000, 'welcome (fresh chat)');
  await until(() => {}, 1, 'x').catch(() => {});
  const posts = rpcPosts.filter((p) => p.type === 'new_session').length;
  check('＋ 对话 sends new_session', posts === nNew + 1, `${nNew} → ${posts}`);
  check('draft is cleared with the old conversation', (await page.inputValue('#input')) === '');
  check('Cmd/Ctrl+Shift+O also starts a new chat', await (async () => { const n = rpcPosts.filter((p) => p.type === 'new_session').length; await page.keyboard.press('Control+Shift+O'); await new Promise((r) => setTimeout(r, 400)); return rpcPosts.filter((p) => p.type === 'new_session').length === n + 1; })());

  // compact button fires a compact RPC.
  await page.click('#compact');
  const t_c = Date.now();
  while (!rpcPosts.some((p) => p.type === 'compact')) {
    if (Date.now() - t_c > 4000) throw new Error('timeout: compact RPC');
    await new Promise((r) => setTimeout(r, 50));
  }
  check('compact button fires compact RPC', true);

  // The `/` command palette is gone: typing "/" does NOT open a palette.
  await page.click('#input');
  await page.keyboard.type('/');
  await new Promise((r) => setTimeout(r, 300));
  const palHidden = await page.evaluate(() => document.getElementById('cmd-palette').hidden);
  check('typing / no longer opens a command palette', palHidden, 'palette visible');

  const errs = consoleErrors.filter((t) => !t.includes('favicon'));
  check('no console errors', errs.length === 0, errs.slice(0, 3).join(' | '));

  // ---- zero-model onboarding (a second server, no -m) ----
  console.log('\n[5] zero-model onboarding');
  const Z0 = PORT + 2;
  // Clean HOME: a fresh user has no configured model → onboarding path.
  const { rmSync, mkdirSync } = await import('node:fs');
  const zhome = '/tmp/zpi-zm-e2e';
  rmSync(zhome, { recursive: true, force: true });
  mkdirSync(zhome, { recursive: true });
  const zpi0 = spawn(ZPI, ['gui', '--no-browser', '--port', String(Z0)], {
    cwd: root, env: { ...process.env, HOME: zhome, ZPI_GUI_TOKEN: TOKEN }, stdio: ['ignore', 'pipe', 'pipe'],
  });
  await new Promise((r) => setTimeout(r, 1500));
  const page0_ctx = await browser.newContext();
  await page0_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const page0 = await page0_ctx.newPage();
  const errs0 = [];
  page0.on('pageerror', (e) => errs0.push(String(e)));
  await page0.goto(`http://127.0.0.1:${Z0}/?token=${TOKEN}`);
  await until(page0, () => document.getElementById('input').disabled, 8000, 'composer disabled');
  const onb = await page0.evaluate(() => ({
    welcome: !document.querySelector('.welcome, .onboarding')?.hidden,
    placeholder: document.getElementById('input').placeholder,
    modelText: document.getElementById('model').textContent.slice(0, 20),
  }));
  check('zero-model: onboarding card visible', onb.welcome, JSON.stringify(onb));
  check('zero-model: composer disabled with guidance', onb.placeholder === '还没有配置模型', JSON.stringify(onb));
  check('zero-model: no page errors', errs0.length === 0, errs0.slice(0, 2).join(' | '));
  await page0.close();
  zpi0.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 500));
  zpi0.kill('SIGKILL');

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
