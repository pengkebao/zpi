// e2e/terminal-pane.spec.mjs — bottom terminal panel (issue #16).
//
// A mock provider streams a `bash` tool call; the REAL agent executes it in a
// real shell, and the shell's streaming output (tool_execution_update with
// partialResult) is mirrored into the bottom terminal panel:
//
//   ▁ toggle opens the panel
//   "$ <command>" header line (accent) appears
//   output lines stream in as the command runs
//   清空 button clears the panel
//
// Run: node e2e/terminal-pane.spec.mjs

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

const PORT = 18580;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-termpane-agent';
const CWD = '/tmp/zpi-termpane-cwd';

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

// Mock OpenAI provider: first call → bash tool (multi-line, slow enough to
// stream); later calls → plain text (turn ends).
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
        if (calls.count === calls.nextBash) {
          const cmd = 'i=0; while [ $i -lt 3 ]; do i=$((i+1)); echo "term-line-$i"; sleep 0.25; done';
          const tc = {
            index: 0,
            id: `call_${calls.count}`,
            type: 'function',
            function: { name: 'bash', arguments: JSON.stringify({ command: cmd }) },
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

  // ---- 1. panel starts closed; ▁ opens it ----
  console.log('\n[1] toggle open/close');
  const initial = await page.evaluate(() => document.getElementById('terminal-panel').hidden);
  check('panel hidden initially', initial);
  await page.click('#toggle-terminal');
  const opened = await until(page, () => !document.getElementById('terminal-panel').hidden, 3000, 'panel open');
  check('▁ opens the panel', !!opened);
  const head = await page.evaluate(() => document.querySelector('.terminal-head')?.textContent || '');
  check('panel header shows 终端', head.includes('终端'));

  // ---- 2. bash tool output streams into the panel ----
  console.log('\n[2] bash output mirrored into panel');
  await page.fill('#input', 'run the loop');
  await page.keyboard.press('Enter');
  // Wait for all three lines to appear (streamed at ~0.25s intervals).
  await until(page, () => {
    const t = document.getElementById('terminal-body');
    const txt = t.textContent;
    return txt.includes('term-line-1') && txt.includes('term-line-2') && txt.includes('term-line-3');
  }, 15000, 'all three lines');
  const snap = await page.evaluate(() => {
    const t = document.getElementById('terminal-body');
    const lines = [...t.querySelectorAll('.tl')].map((l) => ({ txt: l.textContent, cmd: l.className.includes('cmd') }));
    return lines;
  });
  const cmdLine = snap.find((l) => l.txt.startsWith('$ '));
  check('command header line present', !!cmdLine, JSON.stringify(snap));
  check('command header is styled as cmd', cmdLine && cmdLine.cmd);
  check('header shows the real command', cmdLine && cmdLine.txt.includes('while'), JSON.stringify(cmdLine));

  // ---- 3. 清空 clears the panel ----
  console.log('\n[3] clear button');
  await page.click('#terminal-clear');
  const cleared = await until(page, () => document.getElementById('terminal-body').children.length === 0, 3000, 'panel cleared');
  check('清空 empties the panel', !!cleared);

  // ---- 4. collapse via the panel's own ▾ ----
  console.log('\n[4] collapse');
  await page.click('#terminal-toggle');
  const collapsed = await until(page, () => document.getElementById('terminal-panel').hidden, 3000, 'panel closed');
  check('▾ collapses the panel', !!collapsed);

  // ---- 5. non-bash tools do NOT pollute the panel ----
  console.log('\n[5] non-bash tools stay out of the panel');
  await page.click('#toggle-terminal');
  await until(page, () => !document.getElementById('terminal-panel').hidden, 3000, 'panel open again');
  calls.nextBash = 999999; // ensure NO more bash tools fire (plain-text turn only)
  await page.fill('#input', 'plain text turn');
  await page.keyboard.press('Enter');
  await until(page, () => {
    const a = [...document.querySelectorAll('.msg.assistant .body')];
    return a.some((b) => b.textContent.includes('done'));
  }, 10000, 'plain turn finished');
  const after = await page.evaluate(() => document.getElementById('terminal-body').children.length);
  check('panel unchanged after non-bash turn', after === 0, `lines=${after}`);

  const e2 = errs.filter((t) => !t.includes('favicon'));
  check('no page errors', e2.length === 0, e2.slice(0, 3).join(' | '));

  await browser.close();
  zpi.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 600));
  killZpi();
  mock.close();
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
