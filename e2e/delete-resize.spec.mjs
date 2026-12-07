// e2e: sidebar session delete + resizable left/right panes, against a REAL gui.
// Run: node e2e/delete-resize.spec.mjs
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import { readdirSync, rmSync, mkdirSync, copyFileSync, writeFileSync, existsSync } from 'node:fs';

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
const PORT = 18574;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT = '/tmp/zpi-del-agent', PROJ = '/tmp/zpi-del-proj', CWD = '/private/tmp/zpi-del-proj';
let passed = 0, failed = 0;
const check = (name, cond, extra) => { if (cond) { passed++; console.log(`  ok   ${name}`); } else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); } };

// Fresh agent dir with 3 real sessions (real model, one short prompt each).
rmSync(AGENT, { recursive: true, force: true }); rmSync(PROJ, { recursive: true, force: true });
mkdirSync(PROJ, { recursive: true }); mkdirSync(AGENT + '/skills', { recursive: true });
for (const f of ['auth.json', 'models.json']) copyFileSync(path.join(process.env.HOME, '.pi/agent', f), AGENT + '/' + f);
writeFileSync(AGENT + '/settings.json', '{"theme":"dark"}');
const zpi0 = spawn(ZPI, ['-p', '你好', '-m', 'zai-coding-cn/glm-5.3-flash', '--thinking', 'off'], { cwd: PROJ, env: { ...process.env, PI_CODING_AGENT_DIR: AGENT }, stdio: 'ignore' });
await new Promise((r) => zpi0.on('exit', r));
const SESS = AGENT + '/sessions/' + readdirSync(AGENT + '/sessions')[0];
// Two more sessions by copying the first (distinct ids).
const first = readdirSync(SESS).find((x) => x.endsWith('.jsonl'));
for (const [i, id] of [[1, 'bbbbbbbb-0000-0000-0000-000000000001'], [2, 'cccccccc-0000-0000-0000-000000000002']]) {
  const lines = readdirSync(SESS).filter((x) => x.endsWith('.jsonl')).map((x) => SESS + '/' + x).sort();
  const src = lines[0];
  const data = require('fs').readFileSync(src, 'utf8').split('\n');
  const h = JSON.parse(data[0]); h.id = id; data[0] = JSON.stringify(h);
  writeFileSync(`${SESS}/2026-01-0${i + 1}T00-00-00-000Z_${id}.jsonl`, data.join('\n'));
}
const files = () => readdirSync(SESS).filter((x) => x.endsWith('.jsonl')).sort();
console.log('sessions:', files().length);

const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(PORT), '-m', 'zai-coding-cn/glm-5.3-flash', '--thinking', 'off'], {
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
page.setDefaultTimeout(1500);
const errs = []; page.on('pageerror', (e) => errs.push(String(e))); page.on('console', (m) => { if (m.type() === 'error') errs.push(m.text()); });
// The styled <dialog>: Esc / backdrop = cancel, #confirm-ok = confirm.
const confirmState = () => page.locator('#confirm-dialog').evaluate((d) => d.open);
const confirm = async () => { await page.locator('#confirm-ok').click(); await page.waitForTimeout(300); };
const cancel = async (how) => { if (how === 'esc') await page.keyboard.press('Escape'); else await page.locator('#confirm-cancel').click(); await page.waitForTimeout(300); };
await page.goto(`http://127.0.0.1:${PORT}/?token=${TOKEN}`);
await page.waitForFunction(() => document.getElementById('conn')?.textContent === '已连接', null, { timeout: 10000 });
await page.waitForTimeout(1500);
if ((await page.locator('.sess').count()) === 0) await page.locator('#side-left button.toggle').first().click();
await page.waitForTimeout(300);

console.log('\n[1] session delete');
const sess = page.locator('.sess');
check('3 sessions listed', (await sess.count()) === 3, String(await sess.count()));
check('each row has a delete button', (await page.locator('.sess-del').count()) === 3);
check('delete button hidden until hover', await page.locator('.sess-del').first().evaluate((e) => getComputedStyle(e).opacity === '0'));
await sess.first().hover();
await page.waitForTimeout(200);
check('delete button visible on hover', await page.locator('.sess-del').first().evaluate((e) => getComputedStyle(e).opacity === '1'));
// Click the row body (not ×) — must select, not delete.
const beforeSel = await sess.first().getAttribute('class');
await sess.first().locator('.sess-main').click(); await page.waitForTimeout(600);
check('clicking the row selects it', (await sess.first().getAttribute('class')).includes('active'));
// Open on a row, then cancel — nothing is deleted.
await sess.last().hover();
await page.locator('.sess-del').last().click(); await page.waitForTimeout(300);
check('styled dialog opens', await confirmState());
check('dialog is a danger dialog with a solid red button', await page.locator('#confirm-dialog').evaluate((d) => d.classList.contains('danger')) && await page.locator('#confirm-ok').evaluate((b) => b.classList.contains('solid')));
check('dialog shows the session title (escaped)', (await page.locator('#confirm-body').innerHTML()).includes('<b>'));
check('dialog shows message count + file meta', (await page.locator('#confirm-meta').textContent()).includes('条') && (await page.locator('#confirm-meta').textContent()).includes('.jsonl'));
await cancel('esc');
check('Esc closes without deleting', !(await confirmState()) && (await sess.count()) === 3);
await sess.last().hover();
await page.locator('.sess-del').last().click(); await page.waitForTimeout(300);
await page.mouse.click(5, 400); await page.waitForTimeout(300); // backdrop
check('backdrop click closes without deleting', !(await confirmState()) && (await sess.count()) === 3);
await sess.last().hover();
await page.locator('.sess-del').last().click(); await page.waitForTimeout(300);
await cancel();
check('取消 closes without deleting', !(await confirmState()) && (await sess.count()) === 3);
// Delete the LAST row (not active).
const lastName = await sess.last().locator('.t').textContent();
// The file behind the last row (newest-first order matches list_*: sort by name desc).
// Identify the row's file by the session id the backend assigned (stored in
// state; read it back through a tiny hook on the row title).
const lastTitle = (await sess.last().locator('.t').textContent()).trim();
const allIds = await page.evaluate(async () => {
  const r = await fetch('/api/rpc', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ type: 'list_sessions', id: 't' }) });
  return r.status;
});
// The sessions are listed newest-first; the LAST row is the oldest file.
const sorted = files().slice().sort((a, b) => a.localeCompare(b));
const victim = sorted[0];
const victimLock = victim.replace('.jsonl', '.lock');
await sess.last().hover();
await page.locator('.sess-del').last().click(); await page.waitForTimeout(300);
await confirm(); await page.waitForTimeout(1000);
check('non-active session removed from sidebar', (await sess.count()) === 2, String(await sess.count()));
check('file removed on disk', files().length === 2, String(files().length));
check('its .lock sidecar removed too', !existsSync(`${SESS}/${victimLock}`), victimLock);
check('the right file was deleted', !existsSync(`${SESS}/${victim}`) && files().length === 2);
check('notice shown', (await page.locator('.msg.system').allTextContents()).some((t) => t.includes('已删除会话')));
// Delete the ACTIVE one → page starts a fresh chat, then deletes.
await sess.first().hover();
await page.locator('.sess-del').first().click(); await page.waitForTimeout(300);
await confirm(); await page.waitForTimeout(1200);
check('active session deleted (after auto new chat)', (await sess.count()) === 1, String(await sess.count()));
check('fresh chat: title is 新会话, no user messages', (await page.locator('#session-title').textContent()).trim() === '新会话' && (await page.locator('.msg.user').count()) === 0);
check('delete notice visible on the fresh chat', (await page.locator('.msg.system').allTextContents()).some((t) => t.includes('已删除会话')));
check('active session file removed', files().length === 1, String(files().length));

console.log('\n[2] resizable panes');
const w = async () => ({ left: (await page.locator('#side-left').boundingBox()).width, right: (await page.locator('#side-right').boundingBox())?.width ?? 0 });
await page.click('#toggle-right'); await page.waitForTimeout(500);
let b = await w();
check('right pane opened', b.right > 0, JSON.stringify(b));
// Drag the left handle +120px.
const hl = await page.locator('#resize-left').boundingBox();
await page.mouse.move(hl.x + 3, hl.y + 300); await page.mouse.down();
await page.mouse.move(hl.x + 123, hl.y + 300, { steps: 8 }); await page.mouse.up();
await page.waitForTimeout(200);
const a1 = await w();
check('left pane widened by drag', Math.abs(a1.left - (b.left + 120)) < 4, `${b.left} → ${a1.left}`);
check('width persisted (localStorage)', (await page.evaluate(() => localStorage.getItem('zpi.sideW'))) === String(Math.round(a1.left)));
// Drag the right handle left by 100px (fromRight: innerWidth - clientX).
const hr = await page.locator('#resize-right').boundingBox();
await page.mouse.move(hr.x + 3, hr.y + 300); await page.mouse.down();
await page.mouse.move(hr.x - 97, hr.y + 300, { steps: 8 }); await page.mouse.up();
await page.waitForTimeout(200);
const a2 = await w();
check('right pane widened by drag', Math.abs(a2.right - (b.right + 100)) < 4, `${b.right} → ${a2.right}`);
// Chat column still has room (the ≤900px "0 width" class of bug).
const chat = (await page.locator('main.chat').boundingBox()).width;
check('chat column keeps a sane width', chat > 300, String(Math.round(chat)));
// Reload: widths stick.
await page.reload(); await page.waitForFunction(() => document.getElementById('conn')?.textContent === '已连接', null, { timeout: 10000 }); await page.waitForTimeout(800);
await page.click('#toggle-right'); await page.waitForTimeout(300);
const a3 = await w();
check('left width survives reload', Math.abs(a3.left - a1.left) < 4, `${a1.left} → ${a3.left}`);
check('right width survives reload', Math.abs(a3.right - a2.right) < 4, `${a2.right} → ${a3.right}`);
// Clamp: drag far left → not below the minimum.
const hl2 = await page.locator('#resize-left').boundingBox();
await page.mouse.move(hl2.x + 3, hl2.y + 300); await page.mouse.down(); await page.mouse.move(5, hl2.y + 300, { steps: 6 }); await page.mouse.up();
await page.waitForTimeout(200);
check('left pane clamped to a minimum', (await w()).left >= 160, String((await w()).left));

check('no console errors', errs.length === 0, errs.join(' | '));
check('zpi alive', zpi.exitCode === null, log.includes('malloc') ? log.slice(-300) : '');
await browser.close(); zpi.kill();
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
