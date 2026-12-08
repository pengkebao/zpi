// e2e/abort.spec.mjs — the GUI's ■ must stop a running turn.
//
// Regression: `abort` used to be a queued job like any other. The job loop
// is single-threaded and a prompt holds it for the whole turn, so the abort
// only ran AFTER the prompt finished — the button did nothing. Rpc.handleLine
// now runs abort immediately on the HTTP thread (requestAbort is an atomic
// flag). Against a REAL gui + real model: start a long answer, let it
// stream, hit ■, and check the turn settles fast with the partial text kept
// and an 已中断 marker.
//
// Run: node e2e/abort.spec.mjs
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
const PORT = 18573;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT = '/tmp/zpi-abort-agent', PROJ = '/tmp/zpi-abort-proj';
let passed = 0, failed = 0;
const check = (name, cond, extra) => { if (cond) { passed++; console.log(`  ok   ${name}`); } else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); } };

const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(PORT), '-m', 'zai-coding-cn/glm-5.3-flash', '--thinking', 'off'], {
  cwd: existsSync(PROJ) ? PROJ : root, env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT }, stdio: ['ignore', 'pipe', 'pipe'],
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
page.setDefaultTimeout(2500);
const errs = []; page.on('pageerror', (e) => errs.push(String(e)));
await page.goto(`http://127.0.0.1:${PORT}/?token=${TOKEN}`);
await page.waitForFunction(() => document.getElementById('conn')?.textContent === '已连接', null, { timeout: 10000 });
await page.waitForTimeout(800);

// Streamed text is rendered as plain source and re-rendered as markdown
// when the message finalizes, so the raw length can shift a little (e.g.
// `**x**` → `<b>x</b>`); compare a normalized "visible text" instead.
const bodyText = () => page.evaluate(() => [...document.querySelectorAll('.msg.assistant .body')].pop()?.textContent.replace(/[*_`#>]/g, '').replace(/\s+/g, ' ').trim() || '');
const bodyLen = async () => (await bodyText()).length;
const sendText = () => page.evaluate(() => document.getElementById('send').textContent);

console.log('\n[1] ■ stops a streaming turn');
check('send shows ➤ while idle', (await sendText()) === '➤');
await page.fill('#input', '写一篇 3000 字的长文，关于深海生物的演化史，要非常详细');
await page.keyboard.press('Enter');
await page.waitForFunction(() => document.getElementById('send').textContent === '■', null, { timeout: 6000 });
check('send turns into ■ while streaming', true);
check('工作中 indicator is visible', await page.evaluate(() => !document.getElementById('working-indicator').hidden));
await page.waitForTimeout(1800); // let some text arrive
const before = await bodyLen();
check('text was streaming before the stop', before > 20, `len=${before}`);
const tStop = Date.now();
await page.click('#send'); // ■
await page.waitForFunction(() => document.getElementById('send').textContent === '➤', null, { timeout: 8000 });
const latency = Date.now() - tStop;
check('turn settles quickly after ■ (< 3s, not when the model finishes)', latency < 3000, `${latency}ms`);
check('工作中 indicator hidden after the stop', await page.evaluate(() => document.getElementById('working-indicator').hidden));
const after = await bodyLen();
// Markdown finalization may drop a handful of markup characters; anything
// more would mean real text was lost.
check('the partial answer is kept', after >= before - 12, `${before} → ${after}`);
check('an 已中断 marker is shown', await page.evaluate(() => [...document.querySelectorAll('.msg.system, .flag-aborted')].some((e) => e.textContent.includes('已中断') || (!e.hidden && e.classList.contains('flag-aborted')))));
await page.waitForTimeout(2500);
check('no more text arrives after the stop', (await bodyLen()) === after, `${after} → ${await bodyLen()}`);

console.log('\n[2] the next prompt still works after an abort');
await page.fill('#input', '只回复一个字：好');
await page.keyboard.press('Enter');
await page.waitForFunction(() => !document.querySelector('.send.stop'), null, { timeout: 30000 });
const last = await page.evaluate(() => [...document.querySelectorAll('.msg.assistant .body')].pop()?.textContent || '');
check('a fresh turn completes normally', last.length > 0, JSON.stringify(last.slice(0, 20)));

check('no page errors', errs.length === 0, errs.slice(0, 3).join(' | '));
check('zpi alive', zpi.exitCode === null, log.includes('malloc') ? log.slice(-300) : '');
await browser.close(); zpi.kill();
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
