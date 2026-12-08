// e2e/session-model.spec.mjs — switching sessions restores each session's model.
//
// pi replays the model_change / thinking_level_change entries recorded in a
// session file on resume. The GUI's switch_session used to skip that, so
// after clicking into another session the <select> (and the backend) stayed
// on whatever model was active before the switch. Unit test:
// test_rpc_switch_lock.zig "switch_session applies the model recorded in the
// session file". This spec pins the whole path against a REAL gui + a local
// mock model endpoint (two "models" that both stream a fixed reply).
//
// Run: node e2e/session-model.spec.mjs
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import http from 'node:http';
import os from 'node:os';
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
const MOCK_PORT = 18581, GUI_PORT = 18582;
const TOKEN = '0123456789abcdef0123456789abcdef';
const TMP = path.join(os.tmpdir(), `zpi-sessmodel-${process.pid}`);
const AGENT = path.join(TMP, 'agent'), PROJ = path.join(TMP, 'proj');
mkdirSync(path.join(AGENT, 'skills'), { recursive: true });
mkdirSync(PROJ, { recursive: true });
writeFileSync(path.join(AGENT, 'settings.json'), '{"theme":"dark"}');
// Two models under one provider, both hitting the local mock.
writeFileSync(path.join(AGENT, 'models.json'), JSON.stringify({ providers: { mock: {
  baseUrl: `http://127.0.0.1:${MOCK_PORT}/v1`, api: 'openai-completions', apiKey: 'test',
  models: [
    { id: 'alpha', name: 'Alpha', contextWindow: 128000, maxTokens: 4096, reasoning: false },
    { id: 'beta', name: 'Beta', contextWindow: 128000, maxTokens: 4096, reasoning: false },
  ],
} } }));

const requestedModels = []; // model field of every chat-completions body

let passed = 0, failed = 0;
const check = (name, cond, extra) => { if (cond) { passed++; console.log(`  ok   ${name}`); } else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); } };

// Mock OpenAI-compatible chat completions: a short SSE stream, one chunk.
const model = http.createServer((req, res) => {
  if (req.method !== 'POST' || !req.url.endsWith('/chat/completions')) { res.writeHead(404); res.end(); return; }
  let b = ''; req.on('data', (d) => (b += d));
  req.on('end', () => {
    try { requestedModels.push(JSON.parse(b).model); } catch { requestedModels.push(null); }
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const base = { id: 'x', object: 'chat.completion.chunk', created: 1, model: 'm' };
    const chunk = (delta, fin) => res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta, finish_reason: fin ? 'stop' : null }] })}\n\n`);
    chunk({ role: 'assistant', content: '好' }, false);
    chunk({}, true);
    res.write('data: [DONE]\n\n'); res.end();
  });
});
await new Promise((r) => model.listen(MOCK_PORT, r));

const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(GUI_PORT), '-m', 'mock/alpha', '--thinking', 'off'], {
  cwd: PROJ, env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT }, stdio: ['ignore', 'pipe', 'pipe'],
});
let log = ''; zpi.stderr.on('data', (d) => (log += d)); zpi.stdout.on('data', (d) => (log += d));
await new Promise((r) => setTimeout(r, 2500));

const pw = loadPlaywright();
const launchOpts = { headless: true };
try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); } catch { launchOpts.channel = 'chrome'; }
const browser = await pw.chromium.launch(launchOpts);
const ctx = await browser.newContext({ viewport: { width: 1400, height: 800 } });
await ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw')) } }); });
const page = await ctx.newPage();
page.setDefaultTimeout(3000);
const errs = []; page.on('pageerror', (e) => errs.push(String(e)));
// Tap the SSE stream so the test can read what the BACKEND reports (the
// <select> alone would only prove the frontend state).
await page.addInitScript(() => {
  window.__states = []; window.__cmds = [];
  const Orig = window.EventSource;
  window.EventSource = class extends Orig {
    constructor(...a) { super(...a); this.addEventListener('message', (e) => { try { const d = JSON.parse(e.data); if (d.type === 'response') { window.__cmds.push(`${d.command}:${d.success === false ? 'FAIL ' + d.error : 'ok'}`); if (d.command === 'get_state') window.__states.push(d.data?.model); } } catch {} }); }
  };
});
await page.goto(`http://127.0.0.1:${GUI_PORT}/?token=${TOKEN}`);
await page.waitForFunction(() => document.getElementById('conn')?.textContent === '已连接', null, { timeout: 10000 });
await page.waitForTimeout(800);

const sel = () => page.evaluate(() => document.getElementById('model').value);
const sessions = () => page.evaluate(() => [...document.querySelectorAll('.sess-main')].map((e) => e.textContent.replace(/\s+/g, ' ').trim()));
const clickSession = async (i) => { await page.evaluate((k) => document.querySelectorAll('.sess-main')[k].click(), i); await page.waitForTimeout(1200); };
const idle = () => page.waitForFunction(() => !document.querySelector('.send.stop'), null, { timeout: 20000 });

console.log('\n[1] two sessions, each with its own model');
check('starts on mock/alpha', (await sel()) === 'mock/alpha', await sel());
await page.fill('#input', '回复：好'); await page.keyboard.press('Enter');
await idle(); await page.waitForTimeout(400);
const aTitle = await page.evaluate(() => document.getElementById('session-title').textContent);

await page.click('#new-chat'); await page.waitForTimeout(1000);
check('new chat keeps the current model (pi /new behaviour)', (await sel()) === 'mock/alpha', await sel());
await page.selectOption('#model', 'mock/beta'); await page.waitForTimeout(600);
check('set_model to mock/beta', (await sel()) === 'mock/beta', await sel());
await page.fill('#input', '回复：好'); await page.keyboard.press('Enter');
await idle(); await page.waitForTimeout(400);

console.log('\n[2] switching restores the recorded model');
const list = await sessions();
check('both sessions are listed', list.length === 2, JSON.stringify(list));
// Sidebar is newest-first: [0] = beta session, [1] = alpha session.
await page.evaluate(() => { window.__states = []; window.__cmds = []; });
await clickSession(1);
check('→ alpha session: select shows mock/alpha', (await sel()) === 'mock/alpha', await sel());
console.log('   backend get_state models:', JSON.stringify(await page.evaluate(() => window.__states)), '| cmds:', JSON.stringify(await page.evaluate(() => window.__cmds)));
await clickSession(0);
check('→ beta session:  select shows mock/beta', (await sel()) === 'mock/beta', await sel());
await clickSession(1);
check('→ alpha again:   select shows mock/alpha', (await sel()) === 'mock/alpha', await sel());

console.log('\n[3] a page reload restores the same thing (no frontend-only state)');
await page.reload();
await page.waitForFunction(() => document.getElementById('conn')?.textContent === '已连接', null, { timeout: 10000 });
await page.waitForTimeout(1200);
check('reload lands on the last session with its model', (await sel()) === 'mock/alpha', await sel());

console.log('\n[4] the backend really uses it: every request carried the session\'s model');
check('alpha session\'s prompt went out as "alpha"', requestedModels[0] === 'alpha', JSON.stringify(requestedModels));
check('beta session\'s prompt went out as "beta"', requestedModels[1] === 'beta', JSON.stringify(requestedModels));
await clickSession(1); // back on alpha
await page.fill('#input', '回复：好'); await page.keyboard.press('Enter');
await idle(); await page.waitForTimeout(400);
check('after switching back, the prompt goes out as "alpha" again', requestedModels[2] === 'alpha', JSON.stringify(requestedModels));

check('no page errors', errs.length === 0, errs.slice(0, 3).join(' | '));
check('zpi alive', zpi.exitCode === null, log.includes('malloc') ? log.slice(-300) : '');
await browser.close(); zpi.kill('SIGINT');
await new Promise((r) => setTimeout(r, 300)); zpi.kill('SIGKILL');
model.close();
rmSync(TMP, { recursive: true, force: true });
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
