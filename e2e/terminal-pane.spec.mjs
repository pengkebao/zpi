// e2e/terminal-pane.spec.mjs — bottom terminal panel (issue #16).
//
// A mock provider streams a `bash` tool call; the REAL agent executes it in a
// real shell, and the shell's streaming output (tool_execution_update with
// partialResult) is mirrored into the bottom terminal panel:
//
//   a bash tool START auto-opens the panel (it was a hidden feature)
//   first line explains the panel; "$ <command>" header (accent) appears
//   output lines stream in as the command runs
//   清空 clears the panel
//   a manual close is respected for the session; a new session re-arms
//   non-bash tools never open it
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
        // Scripted by the LATEST user message only: "run the loop" → one bash
        // tool call, anything else (incl. the tool result of that call coming
        // back as the next request) → a plain-text turn. Matching the whole
        // body would re-issue the bash forever.
        let wantsBash = false;
        try {
          const msgs = JSON.parse(body).messages || [];
          const last = msgs[msgs.length - 1];
          // Issue the bash only when the LAST message is the user's own
          // "run the loop" — never for the tool result that follows.
          const text = typeof last?.content === 'string' ? last.content : '';
          wantsBash = last?.role === 'user' && /^run the loop$/.test(text.trim());
        } catch {}
        if (wantsBash) {
          calls.bash += 1;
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

  const calls = { count: 0, bash: 0 };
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

  const panelHidden = () => page.evaluate(() => document.getElementById('terminal-panel').hidden);
  const termLines = () => page.evaluate(() => [...document.querySelectorAll('#terminal-body .tl')].map((l) => l.textContent));

  // ---- 1. the panel stays closed until a bash tool STARTS ----
  console.log('\n[1] auto-open on bash start');
  check('panel hidden before any command', await panelHidden());
  await page.fill('#input', 'run the loop');
  await page.keyboard.press('Enter');
  // Opens as soon as the tool call starts — before the output has finished.
  await until(page, () => !document.getElementById('terminal-panel').hidden, 10000, 'auto-opened');
  check('bash tool start opens the panel by itself', true);
  check('▁ button shows active', await page.evaluate(() => document.getElementById('toggle-terminal').classList.contains('active')));
  const hint = (await termLines())[0] || '';
  check('first line explains what the panel is', hint.startsWith('#') && hint.includes('bash'), hint);
  // Wait for all three lines to appear (streamed at ~0.25s intervals).
  await until(page, () => {
    const txt = document.getElementById('terminal-body').textContent;
    return txt.includes('term-line-1') && txt.includes('term-line-2') && txt.includes('term-line-3');
  }, 15000, 'all three lines');
  const lines = await termLines();
  const cmdLine = lines.find((l) => l.startsWith('$ '));
  check('command header line present', !!cmdLine, JSON.stringify(lines));
  check('header shows the real command', cmdLine && cmdLine.includes('while'), String(cmdLine));
  check('▁ still active while streaming', await page.evaluate(() => document.getElementById('toggle-terminal').classList.contains('active')));

  // ---- 2. 清空 clears the panel ----
  console.log('\n[2] clear button');
  await page.click('#terminal-clear');
  const cleared = await until(page, () => document.getElementById('terminal-body').children.length === 0, 3000, 'panel cleared');
  check('清空 empties the panel', !!cleared);

  // ---- 3. user closes it → NOT re-opened by the next command in this session ----
  console.log('\n[3] a manual close wins over auto-open (same session)');
  await page.click('#terminal-toggle');
  check('▾ collapses the panel', await until(page, () => document.getElementById('terminal-panel').hidden, 3000, 'panel closed'));
  await page.fill('#input', 'run the loop');
  await page.keyboard.press('Enter');
  // The turn settles (agent_settled) once the second bash has run.
  await until(page, () => !document.querySelector('.send.stop'), 15000, 'turn finished');
  await until(page, () => [...document.querySelectorAll('.tool .st')].filter((x) => x.textContent === '✓').length >= 2, 5000, 'two bash tools done');
  await page.waitForTimeout(500);
  check('panel stays closed after the user collapsed it', await panelHidden());
  // While hidden the panel is not painted, but the lines were buffered.
  await page.click('#toggle-terminal'); // (also marks "user opened" → not dismissed)
  await until(page, () => !document.getElementById('terminal-panel').hidden, 3000, 'reopened');
  await page.waitForTimeout(100); // paint() is requestAnimationFrame-scheduled
  const buf = await termLines();
  check('its output was still buffered (visible on reopen)', buf.some((l) => l.includes('term-line-1')), JSON.stringify(buf.slice(0, 6)));
  await page.click('#terminal-toggle'); // close again for the next step

  // ---- 4. a new session re-arms the auto-open ----
  console.log('\n[4] new session re-arms auto-open');
  await page.click('#new-chat');
  await until(page, () => document.getElementById('welcome') && !document.getElementById('welcome').hidden, 5000, 'fresh chat');
  await page.fill('#input', 'run the loop');
  await page.keyboard.press('Enter');
  await until(page, () => !document.getElementById('terminal-panel').hidden, 15000, 'auto-opened again');
  check('bash in a fresh session opens the panel again', true);

  // ---- 5. non-bash tools do NOT open / pollute the panel ----
  console.log('\n[5] non-bash tools stay out');
  await page.click('#terminal-toggle'); // close; must stay closed through a plain turn
  check('closed by the user', await panelHidden());
  const before = (await termLines()).length;
  await page.fill('#input', 'plain text turn');
  await page.keyboard.press('Enter');
  await until(page, () => [...document.querySelectorAll('.msg.assistant .body')].some((b) => b.textContent.includes('done')), 10000, 'plain turn finished');
  await page.waitForTimeout(300);
  check('panel not opened by a non-bash turn', await panelHidden());
  check('panel content unchanged', (await termLines()).length === before);
  await page.click('#toggle-terminal');
  await until(page, () => !document.getElementById('terminal-panel').hidden, 3000, 'reopen works');
  const head = await page.evaluate(() => document.querySelector('.terminal-head')?.textContent || '');
  check('▁ reopens; header shows 终端', head.includes('终端'));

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
