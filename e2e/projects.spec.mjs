// e2e/projects.spec.mjs — project-grouped session sidebar (Codex-style:
// projects → sessions under each). The backend groups sessions by the cwd
// recorded in each session file's header (the directory-name encoding is
// lossy, so the real cwd must come from the header). We seed two projects
// (projA, projB) with real session files, point zpi at projA, and verify:
//   1. both projects appear in the sidebar tree with correct names + counts
//   2. expanding a project reveals its sessions
//   3. clicking a session from the OTHER project switches to it (title,
//      history, and the cwd shown in the header all reflect projB) — this
//      is the cross-project switch that must not crash the server.
//
// Run: node e2e/projects.spec.mjs

import { spawn } from 'node:child_process';
import { existsSync, rmSync, mkdirSync, writeFileSync, readFileSync } from 'node:fs';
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

const PORT = 18550;
const TOKEN = '0123456789abcdef0123456789abcdef';
const AGENT_DIR = '/tmp/zpi-proj-agent';
const PROJ_A = '/tmp/zpi-proj-a';
const PROJ_B = '/tmp/zpi-proj-b';

let passed = 0, failed = 0;
function check(name, cond, extra) {
  if (cond) { passed++; console.log(`  ok   ${name}`); }
  else { failed++; console.log(`  FAIL ${name}${extra ? ' — ' + extra : ''}`); }
}
async function until(page, fn, ms = 10000, label = 'condition', arg) {
  const t0 = Date.now();
  for (;;) {
    const v = arg === undefined ? await page.evaluate(fn) : await page.evaluate(fn, arg);
    if (v) return v;
    if (Date.now() - t0 > ms) throw new Error(`timeout: ${label}`);
    await new Promise((r) => setTimeout(r, 60));
  }
}

// A session file: header line (type=session, with the REAL cwd) + a couple of
// messages. The sidebar's project grouping reads the cwd from this header.
// Replicates Store.encodeCwd (lossless percent-encoding): strip leading /
// and \\, then % → %25, / → %2F, \\ → %5C, : → %3A.
function encodeCwd(cwd) {
  let s = cwd;
  while (s.startsWith('/') || s.startsWith('\\')) s = s.slice(1);
  return s.replace(/%/g, '%25').replace(/\//g, '%2F').replace(/\\/g, '%5C').replace(/:/g, '%3A');
}
// Legacy (pre-0.2.0) encoding: / \ : → '-'.
function encodeCwdLegacy(cwd) {
  let s = cwd;
  while (s.startsWith('/') || s.startsWith('\\')) s = s.slice(1);
  return s.replace(/[/\\:]/g, '-');
}

function seedSession(agentDir, id, ts, cwd, firstMsg) {
  // sessions live under <agent_dir>/sessions/--<encoded-cwd>--/
  const sub = agentDir + '/sessions/--' + encodeCwd(cwd) + '--';
  mkdirSync(sub, { recursive: true });
  const lines = [
    JSON.stringify({ type: 'session', version: 3, id, timestamp: ts, cwd }),
    JSON.stringify({ type: 'message', id: 'm1', parentId: null, timestamp: ts, message: { role: 'user', content: firstMsg } }),
    JSON.stringify({ type: 'message', id: 'm2', parentId: 'm1', timestamp: ts, message: { role: 'assistant', content: 'reply to ' + firstMsg } }),
  ];
  writeFileSync(path.join(sub, ts.slice(0, 19).replace(/[:T]/g, '-') + '_' + id + '.jsonl'), lines.join('\n') + '\n');
}

async function run() {
  // Fresh project dirs, each with one seeded session.
  rmSync(PROJ_A, { recursive: true, force: true });
  rmSync(PROJ_B, { recursive: true, force: true });
  mkdirSync(PROJ_A, { recursive: true });
  mkdirSync(PROJ_B, { recursive: true });
  seedSession(AGENT_DIR, 'aaaa1111', '2026-01-01T10:00:00Z', PROJ_A, 'hello A');
  seedSession(AGENT_DIR, 'bbbb2222', '2026-01-02T11:00:00Z', PROJ_B, 'hello B');

  // Legacy-encoded dir for a third project: pre-0.2.0 sessions must be
  // migrated to the lossless encoding at startup (rename), then listed.
  const PROJ_MIG = '/tmp/zpi-proj-mig' + Date.now().toString(36);
  const legacySub = AGENT_DIR + '/sessions/--' + encodeCwdLegacy(PROJ_MIG) + '--';
  const newSub = AGENT_DIR + '/sessions/--' + encodeCwd(PROJ_MIG) + '--';
  mkdirSync(legacySub, { recursive: true });
  const legacyFile = '2026-01-03T09-00-00-000Z_cccc3333.jsonl';
  writeFileSync(path.join(legacySub, legacyFile), [
    JSON.stringify({ type: 'session', version: 3, id: 'cccc3333', timestamp: '2026-01-03T09:00:00Z', cwd: PROJ_MIG }),
    JSON.stringify({ type: 'message', id: 'm1', parentId: null, timestamp: '2026-01-03T09:00:00Z', message: { role: 'user', content: 'legacy session' } }),
  ].join('\n') + '\n');

  const pw = loadPlaywright();
  const launchOpts = { headless: true };
  try { await pw.chromium.launch({ ...launchOpts, timeout: 3000 }); }
  catch { launchOpts.channel = 'chrome'; }
  const browser = await pw.chromium.launch(launchOpts);

  // zpi starts in projA, so its own session (if any) groups under projA.
  const zpi = spawn(ZPI, ['gui', '--no-browser', '--port', String(PORT), '-m', 'Mock/m', '--thinking', 'off'], {
    cwd: PROJ_A,
    env: { ...process.env, ZPI_GUI_TOKEN: TOKEN, PI_CODING_AGENT_DIR: AGENT_DIR },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let zpiLog = '';
  zpi.stderr.on('data', (d) => (zpiLog += d));
  zpi.stdout.on('data', (d) => (zpiLog += d));
  await new Promise((r) => setTimeout(r, 2000));

  const page_ctx = await browser.newContext();
  await page_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const page = await page_ctx.newPage();
  const errs = [];
  page.on('pageerror', (e) => errs.push(String(e)));
  await page.goto(`http://127.0.0.1:${PORT}/?token=${TOKEN}`);
  await until(page, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'connected');

  // ---- 1. both projects appear in the sidebar tree ----
  console.log('\n[1] both projects appear in the sidebar');
  await until(page, () => document.querySelectorAll('.proj').length >= 2, 8000, 'two project headers');
  const projs = await page.evaluate(() =>
    [...document.querySelectorAll('.proj')].map((p) => ({
      name: p.querySelector('.t').textContent,
      count: p.querySelector('.n').textContent,
      cwd: p.title,
    })),
  );
  const aName = path.basename(PROJ_A);
  const bName = path.basename(PROJ_B);
  const names = projs.map((p) => p.name);
  check('projA listed', names.includes(aName), JSON.stringify(projs));
  check('projB listed', names.includes(bName), JSON.stringify(projs));
  const a = projs.find((p) => p.name === aName);
  const b = projs.find((p) => p.name === bName);
  check('projA header carries its cwd', a?.cwd === PROJ_A, JSON.stringify(a));
  check('projB header carries its cwd', b?.cwd === PROJ_B, JSON.stringify(b));
  check('projB count is 1', b?.count === '1', JSON.stringify(b));

  // ---- 1b. legacy dir was migrated at startup ----
  console.log('\n[1b] legacy-encoded dir migrated to lossless encoding');
  const migName = path.basename(PROJ_MIG);
  await until(page, (nm) =>
    [...document.querySelectorAll('.proj .t')].some((t) => t.textContent === nm), 8000, 'migrated project listed', migName);
  const mig = (await page.evaluate(() =>
    [...document.querySelectorAll('.proj')].map((p) => ({ name: p.querySelector('.t').textContent, cwd: p.title })),
  )).find((p) => p.name === migName);
  check('migrated project listed with real cwd', mig?.cwd === PROJ_MIG, JSON.stringify(mig));
  check('legacy dir renamed away', !existsSync(legacySub));
  check('new-encoding dir exists with the session', existsSync(path.join(newSub, legacyFile)));

  // ---- 2. expanding a project reveals its sessions ----
  console.log('\n[2] expanding projB reveals its session');
  await page.evaluate((nm) => {
    const p = [...document.querySelectorAll('.proj')].find((x) => x.querySelector('.t').textContent === nm);
    p.querySelector('.toggle').click();
  }, bName);
  await until(page, () =>
    [...document.querySelectorAll('.sess .t')].some((t) => t.textContent === 'hello B'), 5000, 'projB session visible');
  const bOpen = await page.evaluate((nm) => {
    const p = [...document.querySelectorAll('.proj')].find((x) => x.querySelector('.t').textContent === nm);
    return p.classList.contains('open');
  }, bName);
  check('projB header gets .open after expand', bOpen);

  // ---- 3. cross-project switch: click projB's session ----
  console.log('\n[3] click projB session → switch (title, history, cwd)');
  await page.evaluate(() => {
    const s = [...document.querySelectorAll('.sess')].find((x) => x.querySelector('.t').textContent === 'hello B');
    s.click();
  });
  await until(page, () => document.querySelector('.sess.active .t')?.textContent === 'hello B', 8000, 'active = hello B');
  const st = await until(page, () => {
    const users = [...document.querySelectorAll('.msg.user')].map((m) => m.textContent.trim());
    if (users.includes('hello B')) {
      return {
        title: document.querySelector('.session-title').textContent,
        users,
        cwd: document.getElementById('cwd').textContent,
      };
    }
    return null;
  }, 8000, 'projB history loaded');
  check('title reflects projB session', st.title === 'hello B', JSON.stringify(st));
  check('projB user message loaded', st.users.includes('hello B'), JSON.stringify(st.users));
  check('header cwd shows the real projB path', st.cwd === PROJ_B, JSON.stringify(st.cwd));
  check('server still alive after cross-project switch', !zpi.killed && zpi.exitCode === null, zpiLog.slice(-200));

  // ---- 4. ＋ on a project starts a new session IN that project ----
  console.log('\n[4] ＋ on projA starts a new session in projA');
  await page.evaluate((nm) => {
    const p = [...document.querySelectorAll('.proj')].find((x) => x.querySelector('.t').textContent === nm);
    p.querySelector('.add').click();
  }, aName);
  // The new (empty) session becomes active: the title resets to 新会话 and the
  // header cwd now shows the real projA path (projA has a seeded session, so it
  // is in the project list and the real cwd is resolved — not the --encoded--
  // form, not projB).
  {
    const t0 = Date.now();
    for (;;) {
      const ok = await page.evaluate((p) => {
        const title = document.querySelector('.session-title').textContent;
        const cwd = document.getElementById('cwd').textContent;
        return title === '新会话' && (cwd === p || cwd.includes(p));
      }, PROJ_A);
      if (ok) break;
      if (Date.now() - t0 > 15000) throw new Error('timeout: new session in projA');
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  const cwdText = await page.evaluate(() => document.getElementById('cwd').textContent);
  check('new session header cwd shows real projA path', cwdText === PROJ_A || cwdText.includes(PROJ_A), JSON.stringify(cwdText));
  check('server still alive after new-in-project', zpi.exitCode === null, zpiLog.slice(-200));

  // ---- 5. top-bar ＋ opens the project picker; pick → new session in it ----
  console.log('\n[5] ＋ 新会话 → project picker');
  await page.click('#new-session');
  await until(page, () => !document.getElementById('new-session-menu').hidden, 3000, 'picker open');
  const nsmItems = await page.evaluate(() => [...document.querySelectorAll('#nsm-list .nsm-item')].map((x) => x.querySelector('.n').textContent));
  check('picker lists existing projects', nsmItems.includes(aName) && nsmItems.includes(bName), JSON.stringify(nsmItems));
  // Pick projB → a new session starts in projB.
  await page.evaluate((nm) => {
    const it = [...document.querySelectorAll('#nsm-list .nsm-item')].find((x) => x.querySelector('.n').textContent === nm);
    it.click();
  }, bName);
  await until(page, () => document.getElementById('new-session-menu').hidden, 3000, 'picker closed');
  {
    const t0 = Date.now();
    for (;;) {
      const ok = await page.evaluate((p) => {
        const cwd = document.getElementById('cwd').textContent;
        return cwd === p || cwd.includes(p);
      }, PROJ_B);
      if (ok) break;
      if (Date.now() - t0 > 15000) throw new Error('timeout: new session via picker');
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  check('picking a project starts a session in it', (await page.evaluate(() => document.getElementById('cwd').textContent)).includes(PROJ_B), '');

  // ---- 6. picker "create" starts a session in a brand-new project ----
  console.log('\n[6] picker create → brand-new project');
  const PROJ_C = '/tmp/zpi-proj-c' + Date.now().toString(36);
  // The new project has no session file on disk yet (lazy persist) so it is
  // not in state.projects → the cwd line shows the decoded fallback. The
  // encoding is now lossless, so decode(encode(p)) === p exactly.
  const cDecoded = '/' + decodeURIComponent(encodeCwd(PROJ_C));
  await page.click('#new-session');
  await until(page, () => !document.getElementById('new-session-menu').hidden, 3000, 'picker open (2)');
  await page.fill('#nsm-path', PROJ_C);
  await page.click('#nsm-create');
  await until(page, () => document.getElementById('new-session-menu').hidden, 3000, 'picker closed (2)');
  {
    const t0 = Date.now();
    for (;;) {
      const ok = await page.evaluate((p) => {
        const cwd = document.getElementById('cwd').textContent;
        return cwd.includes(p.real) || cwd.includes(p.decoded);
      }, { real: PROJ_C, decoded: cDecoded });
      if (ok) break;
      if (Date.now() - t0 > 15000) throw new Error('timeout: new project session');
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  // The new project has no session file on disk yet (lazy persist), so it is
  // not in state.projects → the cwd line shows the decoded fallback
  // (encoded dashes → slashes). Accept either the real path or the decoded
  // form, but NOT the raw --encoded-- form.
  const cwdNew = await page.evaluate(() => document.getElementById('cwd').textContent);
  check('new project session cwd is readable', cwdNew.includes(PROJ_C) || cwdNew.includes(cDecoded), JSON.stringify(cwdNew));
  check('new project cwd is not the raw encoded form', !cwdNew.includes('--' + encodeCwd(PROJ_C) + '--'), JSON.stringify(cwdNew));
  check('server still alive after new project', zpi.exitCode === null, zpiLog.slice(-200));

  // ---- 7. mobile viewport (390px): chat column + composer not collapsed ----
  console.log('\n[7] mobile viewport (390px)');
  const mob_ctx = await browser.newContext(({ viewport: { width: 390, height: 844 } }));
  await mob_ctx.addInitScript(() => { Object.defineProperty(navigator, 'serviceWorker', { value: { register: () => Promise.reject(new Error('sw disabled in e2e')) } }); });
  const mob = await mob_ctx.newPage();
  await mob.goto(`http://127.0.0.1:${PORT}/?token=${TOKEN}`);
  await until(mob, () => document.getElementById('conn')?.textContent === '已连接', 8000, 'mobile connected');
  const mw = await mob.evaluate(() => ({
    chat: Math.round(document.querySelector('.chat').getBoundingClientRect().width),
    comp: Math.round(document.getElementById('composer').getBoundingClientRect().width),
  }));
  check('mobile: chat column spans the viewport', mw.chat >= 380, JSON.stringify(mw));
  check('mobile: composer not collapsed', mw.comp >= 300, JSON.stringify(mw));
  await mob.close();

  const e2 = errs.filter((t) => !t.includes('favicon'));
  check('no page errors', e2.length === 0, e2.slice(0, 3).join(' | '));

  await browser.close();
  zpi.kill('SIGINT');
  await new Promise((r) => setTimeout(r, 600));
  zpi.kill('SIGKILL');
}

run().then(
  () => { console.log(`\n${passed} passed, ${failed} failed`); process.exit(failed ? 1 : 0); },
  (e) => { console.error('\nFATAL:', e.message); process.exit(1); },
);
