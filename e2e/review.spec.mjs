// e2e/review.spec.mjs — review/diff pane (spec §11.1, issue #15). The pane
// lists the files the session touched (write/edit), shows a unified diff
// (git vs HEAD), and offers a per-file 撤销 (revert). We point zpi at a MOCK
// OpenAI provider that streams a `write` (new file) then an `edit` (modify a
// tracked file); the real agent runs both against a real git repo, the real
// get_changes/revert_file RPCs drive the pane, and we verify the list, the
// diffs, and that reverting removes each file from the set.
//
// Run: node e2e/review.spec.mjs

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

const PORT = 18540;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-review-agent';
const CWD = '/tmp/zpi-review-cwd';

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
function exec(cmd, args) {
  const { execFileSync } = require('node:child_process');
  return execFileSync(cmd, args, { cwd: CWD, stdio: 'pipe' }).toString();
}

// Mock OpenAI provider: a scripted sequence of tool calls, then plain text.
// Two rounds: prompt 1 does entries 0-1, prompt 2 does entries 2-3.
const SCRIPT = [
  { name: 'write', args: { path: 'newfile.txt', content: 'brand new content\nline two\n' } },
  { name: 'edit', args: { path: 'hello.txt', edits: [{ oldText: 'hello', newText: 'HELLO' }] } },
  { name: 'write', args: { path: 'other.txt', content: 'another new file\n' } },
  { name: 'edit', args: { path: 'hello.txt', edits: [{ oldText: 'world', newText: 'WORLD' }] } },
];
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
        // Each turn (prompt) = 2 tool calls then a text end: count 1,2,3 | 4,5,6 ...
        const inTurn = (calls.count - 1) % 3;
        const turn = Math.floor((calls.count - 1) / 3);
        const step = inTurn < 2 ? SCRIPT[turn * 2 + inTurn] : null;
        if (step) {
          const tc = {
            index: 0,
            id: `call_${calls.count}`,
            type: 'function',
            function: { name: step.name, arguments: JSON.stringify(step.args) },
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
  // Fresh git repo with one committed tracked file.
  rmSync(CWD, { recursive: true, force: true });
  mkdirSync(CWD, { recursive: true });
  writeFileSync(path.join(CWD, 'hello.txt'), 'hello world\n');
  exec('git', ['init', '-q']);
  exec('git', ['config', 'user.email', 't@t']);
  exec('git', ['config', 'user.name', 't']);
  exec('git', ['add', 'hello.txt']);
  exec('git', ['commit', '-qm', 'init']);

  rmSync(AGENT_DIR, { recursive: true, force: true });
  mkdirSync(AGENT_DIR, { recursive: true });
  writeFileSync(path.join(AGENT_DIR, 'models.json'), JSON.stringify({
    providers: {
      Mock: {
        baseUrl: `http://127.0.0.1:${PORT}`,
        apiKey: 'sk-test',
        models: [{ id: 'tooler', name: 'Tooler', api: 'openai-completions', reasoning: false }],
      },
    },
  }));

  const calls = { count: 0 };
  const mock = await mockProvider(PORT, { calls });

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  const zpiPort = PORT + 1;
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(zpiPort), '-m', 'Mock/tooler', '--thinking', 'off'], {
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

  // Open the review pane BEFORE the prompt so the stale watcher re-fetches.
  await page.click('#toggle-right');
  await until(page, () => !document.getElementById('side-right').hidden, 3000, 'pane open');

  // ---- 1. prompt → write + edit → both files appear in the pane ----
  console.log('\n[1] prompt → write+edit → 2 files in review pane');
  await page.fill('#input', 'make changes');
  await page.keyboard.press('Enter');
  // Wait until BOTH files are listed.
  await until(page, () => {
    const paths = [...document.querySelectorAll('#changes .change .path')].map((e) => e.textContent);
    return paths.includes('newfile.txt') && paths.includes('hello.txt');
  }, 15000, 'both files listed');
  const listed = await page.evaluate(() =>
    [...document.querySelectorAll('#changes .change')].map((c) => ({
      path: c.querySelector('.path').textContent,
      badge: c.querySelector('.badge').textContent,
      diff: c.querySelector('.diff').textContent,
    })),
  );
  const nf = listed.find((c) => c.path === 'newfile.txt');
  const hl = listed.find((c) => c.path === 'hello.txt');
  check('newfile.txt listed', !!nf, JSON.stringify(listed));
  check('newfile.txt badge 新增', nf?.badge === '新增', JSON.stringify(nf));
  check('hello.txt listed', !!hl, JSON.stringify(listed));
  check('hello.txt badge 修改', hl?.badge === '修改', JSON.stringify(hl));
  check('newfile diff shows content', (nf?.diff || '').includes('brand new content'), (nf?.diff || '').slice(0, 80));
  check('hello diff shows the edit', (hl?.diff || '').includes('HELLO') && (hl?.diff || '').includes('hello'), (hl?.diff || '').slice(0, 120));
  // The revert-all control is present when there are changes in a git repo.
  const hasRevertAll = await page.evaluate(() => !!document.querySelector('#changes .revert-all'));
  check('全部撤销 button present', hasRevertAll);

  // ---- 2. revert newfile.txt → removed from the set, file gone ----
  console.log('\n[2] revert newfile.txt (new file) → drops from list + deleted');
  await page.evaluate(() => {
    const c = [...document.querySelectorAll('#changes .change')].find((x) => x.querySelector('.path').textContent === 'newfile.txt');
    c.querySelector('.revert').click();
  });
  await until(page, () => {
    const paths = [...document.querySelectorAll('#changes .change .path')].map((e) => e.textContent);
    return !paths.includes('newfile.txt');
  }, 10000, 'newfile reverted');
  const nfDeleted = !existsSync(path.join(CWD, 'newfile.txt'));
  check('newfile.txt removed from list + file deleted on disk', nfDeleted);

  // ---- 3. revert hello.txt → restored to committed, drops from list ----
  console.log('\n[3] revert hello.txt (tracked) → restored + drops from list');
  await page.evaluate(() => {
    const c = [...document.querySelectorAll('#changes .change')].find((x) => x.querySelector('.path').textContent === 'hello.txt');
    c.querySelector('.revert').click();
  });
  await until(page, () => {
    const paths = [...document.querySelectorAll('#changes .change .path')].map((e) => e.textContent);
    return !paths.includes('hello.txt');
  }, 10000, 'hello reverted');
  const helloRestored = readFileSyncSafe(path.join(CWD, 'hello.txt')) === 'hello world\n';
  check('hello.txt restored to committed content', helloRestored, JSON.stringify(readFileSyncSafe(path.join(CWD, 'hello.txt'))));
  const emptyState = await until(page, () => {
    const e = document.querySelector('#changes .empty');
    return e ? e.textContent : '';
  }, 5000, 'empty state').catch(() => '');
  check('empty state shown after all reverted', /还没有改动/.test(emptyState), JSON.stringify(emptyState));

  // ---- 4. second prompt → 2 files → 全部撤销 (confirm) → all cleared ----
  console.log('\n[4] second prompt → 全部撤销 → all cleared');
  await page.fill('#input', 'more changes');
  await page.keyboard.press('Enter');
  await until(page, () => {
    const paths = [...document.querySelectorAll('#changes .change .path')].map((e) => e.textContent);
    return paths.includes('other.txt') && paths.includes('hello.txt');
  }, 15000, 'second-round files listed');
  // Auto-accept the confirm dialog, then click 全部撤销.
  page.once('dialog', (d) => d.accept());
  await page.evaluate(() => document.querySelector('#changes .revert-all').click());
  await until(page, () => {
    const paths = [...document.querySelectorAll('#changes .change .path')].map((e) => e.textContent);
    return !paths.includes('other.txt') && !paths.includes('hello.txt');
  }, 12000, 'all reverted');
  const otherDeleted = !existsSync(path.join(CWD, 'other.txt'));
  const helloRestored2 = readFileSyncSafe(path.join(CWD, 'hello.txt')) === 'hello world\n';
  check('other.txt deleted after 全部撤销', otherDeleted);
  check('hello.txt fully restored after 全部撤销', helloRestored2, JSON.stringify(readFileSyncSafe(path.join(CWD, 'hello.txt'))));
  const sysMsg = await page.evaluate(() =>
    [...document.querySelectorAll('.msg.system')].some((m) => m.textContent.includes('已撤销')),
  );
  check('system message 已撤销 N 个文件 shown', sysMsg);

  const e2 = errs.filter((t) => !t.includes('favicon'));
  check('no page errors', e2.length === 0, e2.slice(0, 3).join(' | '));

  await browser.close();
  zpi.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 600));
  zpi.kill('SIGKILL');
  mock.close();
}

function readFileSyncSafe(p) {
  try { const { readFileSync } = require('node:fs'); return readFileSync(p, 'utf8'); }
  catch { return null; }
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
