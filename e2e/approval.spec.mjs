// e2e/approval.spec.mjs — approval UI (spec §5.4). The approval GATE is
// server-side (a real pre_tool_call listener), so a mocked /api/rpc can't
// trigger it. Instead we point zpi at a MOCK OpenAI provider (via
// PI_CODING_AGENT_DIR/models.json) that streams a `bash` tool call; the real
// agent runs it, the real gate intercepts it, and the real /api/approve
// decides.
//
//   approval ON  → bash tool shows 等待审批 + 允许/拒绝 → 允许 → runs (✓)
//   approval OFF → bash tool runs immediately (no prompt)
//
// Run: node e2e/approval.spec.mjs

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

const PORT = 18520;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-approval-agent';
const CWD = '/tmp/zpi-approval-cwd';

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

// A mock OpenAI-compatible /chat/completions that streams a bash tool call.
function mockProvider(port, { calls }) {
  return new Promise((resolve) => {
    const server = http.createServer((req, res) => {
      const u = new URL(req.url, `http://127.0.0.1:${port}`);
      if (u.pathname !== '/chat/completions') { res.writeHead(404); res.end(); return; }
      let body = '';
      req.on('data', (d) => (body += d));
      req.on('end', () => {
        calls.count += 1;
        res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache', connection: 'keep-alive' });
        // First call of the turn: a bash tool call. Any later call (the agent
        // feeding the tool result back): plain text, so the turn ENDS instead
        // of looping on the same tool call forever.
        if (calls.count === calls.nextBash) {
          const tc = {
            index: 0,
            id: `call_${calls.count}`,
            type: 'function',
            function: { name: 'bash', arguments: JSON.stringify({ command: 'echo approved-marks-run' }) },
          };
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { role: 'assistant', tool_calls: [tc] } }] })}\n\n`);
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] })}\n\n`);
        } else {
          res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { role: 'assistant', content: 'done' } }] })}\n\n`);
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
        models: [{ id: 'bash-tool', name: 'Bash Tool', api: 'openai-completions', reasoning: false }],
      },
    },
  }));

  const calls = { count: 0, nextBash: 1 };
  const mock = await mockProvider(PORT, { calls });

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const zpiPort = PORT + 1;
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(zpiPort), '-m', 'Mock/bash-tool', '--thinking', 'off'], {
    cwd: CWD,
    env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT_DIR },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let zpiLog = '';
  zpi.stderr.on('data', (d) => (zpiLog += d));
  await new Promise((r) => setTimeout(r, 2000));

  const page_ctx = await browser.newContext();
  await page_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const page = await page_ctx.newPage();
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  await page.goto(`http://127.0.0.1:${zpiPort}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'connected');

  // ---- 1. approval ON: bash tool waits, then 允许 runs it ----
  console.log('\n[1] approval ON → bash waits → 允许 → runs');
  await page.click('#approval');
  await until(page, () => document.getElementById('approval').checked, 3000, 'approval on');
  await page.fill('#input', 'run it');
  await page.keyboard.press('Enter');
  // The bash tool block should appear in pending (等待审批) state.
  await until(page, () => {
    const t = document.querySelector('.tool.pending');
    return t && t.querySelector('.name')?.textContent === 'bash';
  }, 8000, 'pending bash tool');
  const pending = await page.evaluate(() => {
    const t = document.querySelector('.tool.pending');
    return t ? { st: t.querySelector('.st').textContent } : null;
  });
  check('bash tool in pending state', pending && pending.st === '等待审批', JSON.stringify(pending));
  // Expand to reveal the 允许/拒绝 buttons.
  await page.evaluate(() => {
    const t = document.querySelector('.tool.pending');
    t.querySelector('.tool-head').click();
  });
  await until(page, () => {
    const t = document.querySelector('.tool.pending .tool-body');
    return t && !t.hidden && t.querySelectorAll('button').length >= 2;
  }, 3000, 'approve buttons');
  const approveBtns = await page.evaluate(() => {
    const t = document.querySelector('.tool.pending .tool-body');
    return [...t.querySelectorAll('button')].map((b) => b.textContent);
  });
  check('允许 + 拒绝 buttons present', approveBtns.includes('允许') && approveBtns.includes('拒绝'), JSON.stringify(approveBtns));
  // Approve.
  await page.evaluate(() => {
    const t = document.querySelector('.tool.pending .tool-body');
    [...t.querySelectorAll('button')].find((b) => b.textContent === '允许').click();
  });
  // After approval the tool runs (bash echo) and finishes (✓).
  await until(page, () => {
    const t = document.querySelector('.tool');
    return t && !t.className.includes('pending') && t.querySelector('.st')?.textContent === '✓';
  }, 12000, 'tool finished after approve');
  const done = await page.evaluate(() => {
    const t = document.querySelector('.tool');
    const body = t.querySelector('.tool-body');
    return { st: t.querySelector('.st').textContent, out: body ? body.textContent : '' };
  });
  check('tool finished (✓) after 允许', done.st === '✓', JSON.stringify(done));
  check('tool output captured', done.out.includes('approved-marks-run') || done.out.length > 0, done.out.slice(0, 80));

  // ---- 2. approval OFF: bash tool runs immediately ----
  console.log('\n[2] approval OFF → bash runs immediately');
  await page.click('#approval');
  await until(page, () => !document.getElementById('approval').checked, 3000, 'approval off');
  calls.nextBash = calls.count + 1; // the next prompt's first call → bash again
  await page.fill('#input', 'run again');
  await page.keyboard.press('Enter');
  // It should go straight to finished without a pending stage.
  await until(page, () => {
    const tools = [...document.querySelectorAll('.tool')];
    const last = tools[tools.length - 1];
    return last && !last.className.includes('pending') && last.querySelector('.st')?.textContent === '✓';
  }, 12000, 'tool ran without approval');
  const noPending = await page.evaluate(() => !document.querySelector('.tool.pending'));
  check('no pending tool when approval off', noPending);

  // ---- 3. approval ON + 拒绝 → tool denied (✗, "user denied") ----
  console.log('\n[3] approval ON → 拒绝 → denied');
  await page.click('#approval');
  await until(page, () => document.getElementById('approval').checked, 3000, 'approval on again');
  calls.nextBash = calls.count + 1;
  await page.fill('#input', 'run third');
  await page.keyboard.press('Enter');
  await until(page, () => {
    const t = document.querySelector('.tool.pending');
    return t && t.querySelector('.name')?.textContent === 'bash';
  }, 8000, 'pending bash (reject)');
  await page.evaluate(() => {
    const t = document.querySelector('.tool.pending');
    t.querySelector('.tool-head').click();
  });
  await until(page, () => {
    const t = document.querySelector('.tool.pending .tool-body');
    return t && !t.hidden && t.querySelectorAll('button').length >= 2;
  }, 3000, 'reject buttons');
  await page.evaluate(() => {
    const t = document.querySelector('.tool.pending .tool-body');
    [...t.querySelectorAll('button')].find((b) => b.textContent === '拒绝').click();
  });
  // After rejection the tool result is an error → the block shows ✗ 失败.
  await until(page, () => {
    const t = document.querySelector('.tool.failed');
    return t && t.querySelector('.st')?.textContent === '✗ 失败';
  }, 12000, 'tool denied');
  const denied = await page.evaluate(() => {
    const t = document.querySelector('.tool.failed');
    const body = t ? t.querySelector('.tool-body') : null;
    return { st: t ? t.querySelector('.st').textContent : '', out: body ? body.textContent : '' };
  });
  check('denied tool shows ✗ 失败', denied.st === '✗ 失败', JSON.stringify(denied));
  check('denial reason surfaced (user denied)', denied.out.includes('denied'), denied.out.slice(0, 80));

  const e2 = errs.filter((t) => !t.includes('favicon'));
  check('no page errors', e2.length === 0, e2.slice(0, 3).join(' | '));

  await browser.close();
  zpi.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 600));
  zpi.kill('SIGKILL');
  mock.close();
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
