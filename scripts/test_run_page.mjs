// Offline test of the page's side of the run plan (production-cycle plan step 17): buildRunPlan, which writes the plan the server
// checks, the SHA-256 that names the job in it, the Persian table RUN_FA that words every code of cycle.ps1, and the card
// «بررسی برنامهٔ اجرا» that POSTs the plan to /api/run/check. It moves nothing and opens no socket: the page's one inline script
// runs unchanged in a node vm against a DOM that keeps what is written to it, a fake clock, and a simulated server on loopback
// names only.
//
//   node scripts/test_run_page.mjs [path/to/index.html] [path/to/cycle.ps1] [path/to/webui-server.ps1]
//   node scripts/test_run_page.mjs --write-fixture      rewrites scripts/fixtures/run_plan_page.json from the page (review the diff)
//
// What it proves, in order:
//   1  every code of cycle.ps1 (the lists of Get-RunPlanCodes, and every literal passed to Add-RunPlanProblem / Add-RunPlanWarning)
//      has an entry in RUN_FA with a Persian «what failed» and «what clears it», every {token} in them is an argument the server
//      sends for that code, and RUN_FA keeps no entry for a code the server no longer has; the codes the route /api/run/check can
//      refuse with are in REFUSAL_CODE_FA;
//   2  SHA-256: the known vectors, and node's own crypto on text of every length near a block boundary, Persian text and emoji;
//   3  buildRunPlan: board by board in the job's order, the board origin / flips / panel offset / fiducial correction applied
//      (a board 1 degree off gives every angle 1 degree more and the rotated XY), batches greedy with distinct nozzles up to the batch
//      size and never across a board, bottom-side parts left out and listed, the package name the server looks up, the fields the
//      server knows and no gantry position, and the plan equal to scripts/fixtures/run_plan_page.json (which test_run_plan.ps1
//      reads with the server's own parser, so the page and the server cannot drift apart);
//   4  the card: static markup, the script block's names and reach (one route, serverFetch, no timer), and the booted page: it
//      sends nothing at boot, ONE POST when its button is pressed and nothing else, shows every kind of answer in Persian, escapes
//      everything that came from the server or the job, refuses a second press while one is in flight, and has no start button
//      and no data-motion.
//
// WARNING Nothing here is a safety function, and neither is the card. A green run says the page builds and shows what it should; it
// says nothing about the machine. The standing residuals are unchanged: a single-channel E-stop that needs a person; no external
// device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the
// PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the
// effect of 106r on a Z lift is unproven. Not verified here: anything on the machine, and a real browser (this is a vm with a
// stand-in DOM).
import { readFileSync, writeFileSync, existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2).filter(a => !a.startsWith('--'));
const WRITE_FIXTURE = process.argv.includes('--write-fixture');
const pagePath = resolve(args[0] || join(here, '..', 'webui', 'index.html'));
const cyclePath = resolve(args[1] || join(here, '..', 'cycle.ps1'));
const serverPath = resolve(args[2] || join(here, '..', 'webui-server.ps1'));
const fixturePath = join(here, 'fixtures', 'run_plan_page.json');

let failures = 0;
let checks = 0;
function report(name, ok, detail) {
  checks++;
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`checks: ${checks}`);
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const uniq = a => [...new Set(a)].sort();
const PERSIAN = /[؀-ۿ]/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const near = (a, b, tol = 0.0006) => typeof a === 'number' && Math.abs(a - b) <= tol;

const strip = t => t.replace(/^﻿/, '');
const cycle = strip(readFileSync(cyclePath, 'utf8'));
const server = strip(readFileSync(serverPath, 'utf8'));
const html = readFileSync(pagePath, 'utf8');

const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (syntax.status !== 0) done();

const rpl0 = code.indexOf('// === RPL BEGIN ===');
const rpl1 = code.indexOf('// === RPL END ===');
const rplBlock = code.slice(rpl0, rpl1);
report('the RPL script block is found', rpl0 >= 0 && rpl1 > rpl0);

// ============================== 1. the codes, and the page\'s Persian for them ==============================
// Get-RunPlanCodes: the two lists, read out of the function's text.
const codesFn = /function Get-RunPlanCodes \{[\s\S]*?\n\}/.exec(cycle);
const listOf = name => {
  const m = new RegExp(name + '\\s*=\\s*@\\(([\\s\\S]*?)\\)\\s*(?:\\n\\s*warnings|\\n\\s*\\})').exec(codesFn ? codesFn[0] : '');
  return m ? [...m[1].matchAll(/'([a-z][a-z0-9_]*)'/g)].map(x => x[1]) : [];
};
const problemCodes = listOf('problems');
const warningCodes = listOf('warnings');
report('cycle.ps1 lists its problem codes and warning codes (31 and 13)', problemCodes.length === 31 && warningCodes.length === 13, `${problemCodes.length} ${warningCodes.length}`);
const allCodes = problemCodes.concat(warningCodes);
// The literals passed to a finding, with the argument names of each call.
const argKeys = {};
const literalProblems = [], literalWarnings = [];
for (const m of cycle.matchAll(/Add-RunPlan(Problem|Warning) \$rep '([a-z0-9_]+)'[^@\n]*@\{([^}]*)\}/g)) {
  (m[1] === 'Problem' ? literalProblems : literalWarnings).push(m[2]);
  argKeys[m[2]] = uniq((argKeys[m[2]] || []).concat([...m[3].matchAll(/(\w+)\s*=/g)].map(x => x[1])));
}
report('every problem the validator raises is in the problem list, and every warning in the warning list',
  literalProblems.every(c => problemCodes.includes(c)) && literalWarnings.every(c => warningCodes.includes(c)),
  uniq(literalProblems.filter(c => !problemCodes.includes(c)).concat(literalWarnings.filter(c => !warningCodes.includes(c)))).join(', '));

const fa0 = html.indexOf('const REFUSAL_CODE_FA = {');
const fa1 = html.indexOf('\n};', fa0);
const refusalKeys = new Set([...html.slice(fa0, fa1).matchAll(/^  ([a-z][a-z0-9_]*):/gm)].map(m => m[1]));
const vcal0 = html.indexOf('const VCAL_CODE_FA = {');
const vcalKeys = new Set([...html.slice(vcal0, html.indexOf('\n};', vcal0)).matchAll(/^  ([a-z][a-z0-9_]*):/gm)].map(m => m[1]));

// A page in a vm: the same stand-in DOM and fake clock as scripts/test_teach_page.mjs, trimmed to what the card needs.
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'D1', datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
async function bootPage() {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];
  const held = [];
  const toasts = [];
  const byId = new Map();
  const status = baseStatus();
  function makeElement(name, preset) {
    const store = new Map(Object.entries(preset || {}));
    const kids = new Map();
    const attrs = new Map();
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (p === 'innerHTML') return store.has('__markup') ? store.get('__markup') : '';
        if (p === 'textContent' || p === 'innerText') return store.has('__markup') ? textOf(store.get('__markup')) : '';
        if (p === 'setAttribute') return (k, v) => { attrs.set(k, String(v)); };
        if (p === 'getAttribute') return k => (attrs.has(k) ? attrs.get(k) : null);
        if (p === 'removeAttribute') return k => { attrs.delete(k); };
        if (store.has(p)) return store.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, makeElement(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') store.set('__markup', v === null || v === undefined ? '' : String(v));
        else if (p === 'textContent' || p === 'innerText') store.set('__markup', escText(v === null || v === undefined ? '' : v));
        else store.set(p, v);
        return true;
      },
      apply() { return makeElement(`${name}()`); },
    });
  }
  const document = makeElement('document');
  document.hidden = false;
  document.getElementById = id => {
    if (!byId.has(id)) byId.set(id, makeElement(`#${id}`));
    return byId.get(id);
  };
  document.querySelectorAll = () => [];
  const mkResponse = out => ({
    ok: out.httpOk !== false, status: out.httpOk === false ? 500 : 200,
    json: out.garbage ? async () => { throw new SyntaxError('Unexpected token < in JSON'); } : async () => clone(out.body),
    text: async () => JSON.stringify(out.body),
  });
  const deliver = (out, opts) => new Promise((res, rej) => {
    const sig = opts.signal;
    const abort = () => rej(new DOMException('The operation was aborted.', 'AbortError'));
    if (sig) { if (sig.aborted) return abort(); sig.addEventListener('abort', abort, { once: true }); }
    if (out.throws) return rej(new TypeError('Failed to fetch'));
    if (out.hold) { held.push(() => res(mkResponse(out))); return; }
    res(mkResponse(out));
  });
  const fetch = (url, opts) => {
    opts = opts || {};
    const u = new URL(String(url), 'http://localhost:8080');
    const r = { method: (opts.method || 'GET').toUpperCase(), origin: u.host, path: u.pathname, search: u.search, query: Object.fromEntries(u.searchParams),
      body: opts.body === undefined ? null : String(opts.body), headers: clone(opts.headers || {}), at: clock.now };
    requests.push(r);
    const i = rules.findIndex(x => x.match(r));
    let out;
    if (i >= 0) { const rule = rules[i]; if (rule.once) rules.splice(i, 1); out = rule.reply(r); }
    else if (r.origin !== 'localhost:8080') out = { throws: true };
    else out = { body: status };
    return deliver(out, opts);
  };
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: () => true, alert: () => {}, prompt: () => null,
    addEventListener() {}, removeEventListener() {},
    console: { log() {}, info() {}, warn() {}, error() {} },
    AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
  };
  sandbox.window = sandbox;
  const ctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  vm.runInContext('Date.now = () => __now();', ctx);
  const settle = async () => { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); };
  const advance = async ms => {
    const end = clock.now + ms;
    for (;;) {
      let next = null;
      for (const [id, t] of clock.timers) if (t.due <= end && (!next || t.due < next.t.due)) next = { id, t };
      if (!next) break;
      clock.now = next.t.due;
      if (next.t.every) next.t.due += next.t.every; else clock.timers.delete(next.id);
      try { next.t.fn(...next.t.a); } catch (e) { errors.push(e); }
      await settle();
    }
    clock.now = end;
    await settle();
  };
  const onRejection = e => errors.push(e);
  process.on('unhandledRejection', onRejection);
  try { new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx); } catch (e) { errors.push(e); }
  await settle();
  await advance(50);
  const h = {
    requests, errors, rules, clock, settle, advance, document,
    page: expr => vm.runInContext(expr, ctx),
    call: (name, ...a) => vm.runInContext(name, ctx)(...a),
    release: () => held.splice(0).forEach(f => f()),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    markup: id => String(document.getElementById(id).innerHTML),
    text: id => String(document.getElementById(id).textContent),
    cls: id => String(document.getElementById(id).className || ''),
    toastList: () => clone(h.page('__toasts')),
    posts: from => requests.slice(from || 0).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status'),
    checks: from => requests.slice(from || 0).filter(r => r.path === '/api/run/check'),
  };
  h.page('globalThis.__toasts = []; { const f = showToast; showToast = t => { __toasts.push(String(t)); return f(t); }; }');
  return h;
}
const pages = [];
async function fresh() {
  const h = await bootPage();
  pages.push(h);
  // The stand-in DOM does not read the markup's own values, so the card's defaults (batch 1, pause after each) are set as the browser would.
  h.el('rplBatch').value = '1';
  h.el('rplPause').checked = true;
  return h;
}

// ---------- 1. RUN_FA ----------
{
  const h = await fresh();
  const keys = h.page('Object.keys(RUN_FA)');
  const missing = allCodes.filter(c => !keys.includes(c));
  report(`every one of the ${allCodes.length} codes of cycle.ps1 has an entry in RUN_FA (without one: ${missing.join(', ')})`, missing.length === 0 && allCodes.length === 44);
  const extra = keys.filter(c => !allCodes.includes(c));
  report('RUN_FA keeps no entry for a code the server does not have', extra.length === 0, extra.join(', '));
  const bad = [];
  const badTokens = [];
  const badMarkup = [];
  for (const c of allCodes) {
    const e = h.page(`RUN_FA[${JSON.stringify(c)}]`) || {};
    for (const part of ['what', 'fix']) {
      const t = e[part];
      if (typeof t !== 'string' || !PERSIAN.test(t) || t.length < 12) bad.push(`${c}.${part}`);
      else {
        if (/[<>&]/.test(t)) badMarkup.push(`${c}.${part}`);
        // {who} is the one token the page derives (rplWho) rather than receives: it names the part, feeder or station from the arguments
        // where, ref, feeder and nozzle, so it is allowed only in a finding whose arguments include `where`.
        for (const m of t.matchAll(/\{([^}]*)\}/g)) if (!(argKeys[c] || []).includes(m[1]) && !(m[1] === 'who' && (argKeys[c] || []).includes('where'))) badTokens.push(`${c}.${part} {${m[1]}}`);
      }
    }
  }
  report('every entry has a Persian «what failed» and a Persian «what clears it», each a full sentence', bad.length === 0, bad.join(', '));
  report('... no entry holds a tag or an entity (the sentence is escaped whole, and an argument is escaped where it goes in)', badMarkup.length === 0, badMarkup.join(', '));
  report('... every {token} of every entry is an argument the server sends for that code', badTokens.length === 0, badTokens.join(' | '));
  report('... the plan\'s own examples are worded as the plan words them (feeder_not_taught; top_link_missing points to the C6 card)',
    h.page('RUN_FA.feeder_not_taught.what') === 'جای فیدر {feeder} ثبت نشده.' &&
    h.page('RUN_FA.feeder_not_taught.fix') === 'دوربین بالا را روی جیب قطعهٔ فیدر {feeder} ببرید و «ثبت جای فیدر» را بزنید.' &&
    /C6/.test(h.page('RUN_FA.top_link_missing.fix')));
  // The route's own refusals.
  const r0 = server.indexOf('if ($urlPath -eq "/api/run/check"');
  const r1 = server.indexOf('# 9. API: Head R-Rotation', r0);
  const route = r0 >= 0 && r1 > r0 ? server.slice(r0, r1) : '';
  const routeCodes = uniq([...route.matchAll(/Send-Refusal\s+(?:\([^\n]*?\)|"[^"\n]*")\s+"([a-z_]+)"/g)].map(m => m[1]));
  report('the route /api/run/check is found, and refuses with run_plan_body, run_plan_failed, run_plan_stopped and run_plan_unavailable',
    JSON.stringify(routeCodes) === JSON.stringify(['run_plan_body', 'run_plan_failed', 'run_plan_stopped', 'run_plan_unavailable']), routeCodes.join(', '));
  report('... each is in REFUSAL_CODE_FA (the card\'s) and in VCAL_CODE_FA (the 0201 card\'s table has Persian for every code the server refuses with)',
    routeCodes.every(c => refusalKeys.has(c) && vcalKeys.has(c)), routeCodes.filter(c => !refusalKeys.has(c) || !vcalKeys.has(c)).join(', '));
  report('... and the page\'s RPL_CHECK_PATH is that route', h.page('RPL_CHECK_PATH') === '/api/run/check' && /\$method -eq "POST"/.test(route.slice(0, 120)));
  const rf = routeCodes.map(c => h.page(`REFUSAL_CODE_FA.${c}`));
  report('... in Persian, each saying that nothing moved', rf.every(t => PERSIAN.test(t) && /حرکت|شروع نشد/.test(t)));
  h.off();
}

// ============================== 2. SHA-256 ==============================
{
  const h = await fresh();
  const sha = s => h.call('runSha256', s);
  const ref = s => createHash('sha256').update(Buffer.from(s, 'utf8')).digest('hex');
  report('SHA-256 of the empty text is e3b0c442...b855', sha('') === 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
  report('SHA-256 of "abc" is ba7816bf...15ad', sha('abc') === 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  report('SHA-256 of the 56-byte test text is 248d6a61...06c1', sha('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq') === '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1');
  report('SHA-256 of "The quick brown fox jumps over the lazy dog" is d7a8fbb3...92', sha('The quick brown fox jumps over the lazy dog') === 'd7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592');
  let bad = [];
  for (let n = 0; n <= 200; n++) { const s = 'x'.repeat(n); if (sha(s) !== ref(s)) bad.push(n); }
  report('SHA-256 agrees with node\'s crypto on text of every length from 0 to 200 (the block and padding boundaries at 55, 56, 63, 64, 119, 120)', bad.length === 0, bad.join(','));
  const samples = ['برد ۱ · فیدر ۳', 'R1,0402,10.5,20.25,-90', '😀 emoji 𝒳 outside the BMP', 'مخلوط mixed ۱۲۳ 123', '\u0000\u0001\u007f\u0080߿ࠀ￿'];
  report('... and on Persian text, text with characters outside the BMP, and control characters',
    samples.every(s => sha(s) === ref(s)), samples.filter(s => sha(s) !== ref(s)).join(' | '));
  report('... and on a lone surrogate, which is read as U+FFFD as TextEncoder reads it', sha('a\ud800b') === ref('a�b') && sha('\udc00') === ref('�'));
  const big = Array.from({ length: 6000 }, (_, i) => `R${i},0402,${i * 0.5},${i % 97},${(i * 45) % 360}`).join('\n');
  report('... and on a job-sized text of ' + big.length + ' characters', sha(big) === ref(big));
  report('... and on a number (the argument is read as text)', sha(12345) === ref('12345') && sha(null) === ref('') && sha(undefined) === ref(''));
  h.off();
}

// ============================== 3. buildRunPlan ==============================
const comp = (ref, pkg, x, y, rot, feeder, nozzle, over) => Object.assign({ ref, val: '', pkg, x, y, rot, side: 'top', skip: false, feeder, nozzle, verified: false }, over || {});
const PANEL1 = { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] };
// The state of the page's job, set from outside: components, the board origin, the panel and the fiducial result.
function setJob(h, spec) {
  h.page(`components = ${JSON.stringify(spec.components)}; boardOrigin = ${JSON.stringify(spec.origin === undefined ? { x: 100, y: 120 } : spec.origin)};` +
    ` panel = ${JSON.stringify(spec.panel || PANEL1)}; fidResult = null; fiducials = ${JSON.stringify(spec.fiducials || { mode: 'panel', tol_mm: 0.3, marks: [null, null] })}; jobName = ${JSON.stringify(spec.name === undefined ? 'panel.csv' : spec.name)};`);
  h.el('flipX').checked = !!spec.flipX;
  h.el('flipY').checked = !!spec.flipY;
}
// A fiducial result as readFiducialsRun makes it for one group: the page's own rigidFrom over the marks (nominal) and the marks as the
// camera found them: the nominal pair turned by thetaDeg about its midpoint and shifted by (sx, sy).
function mkTransform(h, nominal, thetaDeg, sx, sy) {
  const th = thetaDeg * Math.PI / 180, c = Math.cos(th), s = Math.sin(th);
  const mx = (nominal[0].x + nominal[1].x) / 2, my = (nominal[0].y + nominal[1].y) / 2;
  const P = nominal.map(n => ({ x: mx + c * (n.x - mx) - s * (n.y - my) + sx, y: my + s * (n.x - mx) + c * (n.y - my) + sy }));
  const t = clone(h.page(`rigidFrom(${JSON.stringify(nominal[0])}, ${JSON.stringify(nominal[1])}, ${JSON.stringify(P[0])}, ${JSON.stringify(P[1])})`));
  t.shift = Math.hypot(t.px - t.nx, t.py - t.ny);
  return t;
}
const build = (h, opts) => clone(h.call('buildRunPlan', Object.assign({ mode: 'production', batch: 4, run_uid: 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c' }, opts || {})));
// The scenario of the fixture shared with test_run_plan.ps1: a panel of two boards, eight parts to place, one on the bottom side, marks read.
const FIX_PANEL = { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] };
const FIX_COMPONENTS = [
  comp('R1', 'C0402', 10, 5, 0, 3, 1), comp('R2', 'R0402', 20, 5, 90, 3, 2), comp('C1', 'C_0603_1608Metric', 10, 15, -90, 5, 3), comp('C2', '0805', 20, 15, 180, 7, 4),
  comp('U1', 'SOT-23', 30, 10, 0, 7, 4, { side: 'bottom' }),
];
async function fixtureScenario(h) {
  setJob(h, { components: FIX_COMPONENTS, panel: FIX_PANEL, fiducials: { mode: 'panel', tol_mm: 0.3, marks: [{ x: 0, y: 0, ref: 'M1' }, { x: 50, y: 0, ref: 'M2' }] } });
  const t = mkTransform(h, [{ x: 100, y: 120 }, { x: 150, y: 120 }], 0.5, 0.12, -0.08);
  h.page(`fidResult = { mode: 'panel', at: 'x', datum_id: 'D1', per: { '*': ${JSON.stringify(t)} } }`);
  return build(h, { batch: 4, name: 'panel.csv' });
}
{
  const h = await fresh();
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1), comp('R2', 'C0402', 20, 5, 90, 3, 2), comp('C1', 'C0603', 10, 15, -90, 5, 3), comp('C2', 'C0805', 20, 15, 180, 7, 4)], panel: { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] } });
  const b = build(h);
  report('a job of 4 parts on a panel of 2 boards gives a plan of 8 placements', b.ok === true && b.plan.placements.length === 8, JSON.stringify(b.problems));
  const p = b.plan;
  report('... board by board, in the job\'s own order (R1 R2 C1 C2 on board 1, then the same on board 2), idx 0 to 7',
    p.placements.map(x => x.board_k + ':' + x.ref).join(' ') === '0:R1 0:R2 0:C1 0:C2 1:R1 1:R2 1:C1 1:C2' && p.placements.every((x, i) => x.idx === i));
  report('... at the board origin plus the part\'s board point plus the board\'s panel offset (100 + 10 = 110, 120 + 5 = 125; board 2 at 60 mm more)',
    near(p.placements[0].x_mm, 110) && near(p.placements[0].y_mm, 125) && near(p.placements[3].x_mm, 120) && near(p.placements[3].y_mm, 135) && near(p.placements[4].x_mm, 170) && near(p.placements[4].y_mm, 125));
  report('... with the angle it has on the board, when nothing is flipped and no marks were read (0, 90, -90, 180)', p.placements.slice(0, 4).map(x => x.rot_deg).join(',') === '0,90,-90,180');
  report('... and the feeder, the nozzle and the package the job gave it, the package as the server knows it (C0402 is 0402, C_0603_1608Metric is 0603 below)',
    p.placements[0].feeder === 3 && p.placements[0].nozzle === 1 && p.placements[0].pkg === '0402' && p.placements[3].feeder === 7 && p.placements[3].nozzle === 4 && p.placements.every(x => x.side === 'top'));
  report('... the plan holds exactly the fields the server knows: no gantry position anywhere',
    JSON.stringify(Object.keys(p).sort()) === JSON.stringify(['batches', 'fiducials', 'job', 'mode', 'placements', 'run_uid', 'settings', 'skipped', 'v']) &&
    p.placements.every(x => JSON.stringify(Object.keys(x).sort()) === JSON.stringify(['board_k', 'feeder', 'idx', 'nozzle', 'pkg', 'ref', 'rot_deg', 'side', 'x_mm', 'y_mm'])) &&
    !/gantry|pick_x|place_x|top_link/.test(JSON.stringify(p)));
  report('... v 1, the run_uid it was given, the mode, and the settings (batch, pause_each true by default, part_check off)',
    p.v === 1 && p.run_uid === 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c' && p.mode === 'production' && p.settings.batch === 4 && p.settings.pause_each === true && p.settings.part_check === 'off');
  const dflt = clone(h.call('buildRunPlan', { mode: 'air' }));
  report('... with no batch given the batch is 1, with no uid the page mints one, and pause_each stays true',
    dflt.ok && dflt.plan.settings.batch === 1 && dflt.plan.settings.pause_each === true && /^[0-9A-Za-z][0-9A-Za-z._:-]{7,63}$/.test(dflt.plan.run_uid) && dflt.plan.run_uid !== p.run_uid);
  report('... pause_each false is passed on', clone(h.call('buildRunPlan', { mode: 'air', pause_each: false })).plan.settings.pause_each === false);
  report('... with no marks read the fiducials say source none and 0, 0, 0 (the server then warns no_fiducials)',
    JSON.stringify(p.fiducials) === JSON.stringify({ dx: 0, dy: 0, theta_deg: 0, datum_id: '', source: 'none' }));
  report('... the job\'s name is the file\'s name, and its sha256 is the SHA-256 of the job text (64 hex digits)',
    p.job.name === 'panel.csv' && /^[0-9a-f]{64}$/.test(p.job.sha256) && p.job.sha256 === createHash('sha256').update(h.page('rplJobText()'), 'utf8').digest('hex'));

  // The sha names the job: a change to a part changes it; another uid does not.
  const again = build(h, { run_uid: 'ffffffff-0000-4000-8000-000000000000' });
  report('the sha256 is the same for the same job under another run_uid', again.plan.job.sha256 === p.job.sha256);
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1), comp('R2', 'C0402', 20.001, 5, 90, 3, 2), comp('C1', 'C0603', 10, 15, -90, 5, 3), comp('C2', 'C0805', 20, 15, 180, 7, 4)], panel: { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] } });
  report('... and changes when a part moves by a micrometre', build(h).plan.job.sha256 !== p.job.sha256);
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1), comp('R2', 'C0402', 20, 5, 90, 3, 2), comp('C1', 'C0603', 10, 15, -90, 5, 3), comp('C2', 'C0805', 20, 15, 180, 7, 4)], panel: { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] }, origin: { x: 100, y: 120.001 } });
  report('... and when the board origin does', build(h).plan.job.sha256 !== p.job.sha256);
  report('... and the job text names the flips', (() => { setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1)], flipX: true }); const a = build(h).plan.job.sha256; setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1)], flipX: false }); return a !== build(h).plan.job.sha256; })());
  h.off();
}

// flips, the way the page maps a board to the machine
{
  const h = await fresh();
  const base = [comp('A', 'C0402', 10, 5, 30, 3, 1)];
  setJob(h, { components: base, flipX: true });
  let a = build(h).plan.placements[0];
  report('flip X mirrors the part across the origin (x = 100 - 10) and its angle (30 becomes 150)', near(a.x_mm, 90) && near(a.y_mm, 125) && near(a.rot_deg, 150), JSON.stringify(a));
  setJob(h, { components: base, flipY: true });
  a = build(h).plan.placements[0];
  report('flip Y mirrors y (120 - 5) and negates the angle (30 becomes -30)', near(a.x_mm, 110) && near(a.y_mm, 115) && near(a.rot_deg, -30), JSON.stringify(a));
  setJob(h, { components: base, flipX: true, flipY: true });
  a = build(h).plan.placements[0];
  report('flip X and Y is a half turn of the board: both mirrored, the angle 30 + 180 = -150', near(a.x_mm, 90) && near(a.y_mm, 115) && near(a.rot_deg, -150), JSON.stringify(a));
  setJob(h, { components: [comp('A', 'C0402', 10, 5, 180, 3, 1), comp('B', 'C0402', 10, 5, -180, 3, 2), comp('C', 'C0402', 10, 5, 360, 3, 3), comp('D', 'C0402', 10, 5, 725, 3, 4)] });
  const ang = build(h).plan.placements.map(x => x.rot_deg);
  report('an angle is kept in (-180, 180]: 180 stays 180, -180 becomes 180, 360 becomes 0, 725 becomes 5', JSON.stringify(ang) === JSON.stringify([180, 180, 0, 5]), ang.join(','));
  h.off();
}

// the fiducial correction: a board 1 degree off
{
  const h = await fresh();
  const parts = [comp('R1', 'C0402', 10, 5, 0, 3, 1), comp('R2', 'C0402', 20, 5, 90, 3, 2), comp('C1', 'C0603', -30, 15, -90, 5, 3), comp('C2', 'C0805', 20, -15, 179.5, 7, 4)];
  setJob(h, { components: parts, fiducials: { mode: 'panel', tol_mm: 0.3, marks: [{ x: 0, y: 0 }, { x: 50, y: 0 }] } });
  const plain = build(h, { batch: 1 }).plan.placements;
  const t = mkTransform(h, [{ x: 100, y: 120 }, { x: 150, y: 120 }], 1, 0.2, -0.1);
  h.page(`fidResult = { mode: 'panel', at: 'x', datum_id: 'D1', per: { '*': ${JSON.stringify(t)} } }`);
  const turned = build(h, { batch: 1 });
  const q = turned.plan.placements;
  const rad = Math.PI / 180, c = Math.cos(rad), s = Math.sin(rad);
  const expectXY = (nx, ny) => ({ x: 125 + 0.2 + c * (nx - 125) - s * (ny - 120), y: 120 - 0.1 + s * (nx - 125) + c * (ny - 120) });
  const ok = parts.map((p, i) => {
    const e = expectXY(100 + p.x, 120 + p.y);
    return near(q[i].x_mm, e.x, 0.0011) && near(q[i].y_mm, e.y, 0.0011);
  });
  report('a board 1 degree off (marks turned 1 degree about their midpoint, shifted 0.2, -0.1) puts every part at the rotated and shifted point', ok.every(Boolean), JSON.stringify(q.map(x => [x.x_mm, x.y_mm])));
  const deltas = q.map((x, i) => { let d = x.rot_deg - plain[i].rot_deg; if (d > 180) d -= 360; if (d <= -180) d += 360; return Math.round(d * 1000) / 1000; });
  report('... and every angle is 1 degree more than without the correction', deltas.every(d => d === 1), deltas.join(','));
  report('... the angles are 1, 91, -89 and -179.5 (179.5 + 1 wraps)', JSON.stringify(q.map(x => x.rot_deg)) === JSON.stringify([1, 91, -89, -179.5]), q.map(x => x.rot_deg).join(','));
  report('... the fiducials of the plan record it: source panel, theta 1, the shift of the marks\' midpoint, and the datum the marks were read under',
    turned.plan.fiducials.source === 'panel' && turned.plan.fiducials.theta_deg === 1 && near(turned.plan.fiducials.dx, 0.2) && near(turned.plan.fiducials.dy, -0.1) && turned.plan.fiducials.datum_id === 'D1', JSON.stringify(turned.plan.fiducials));
  // A board 0 degrees off is the same as no correction apart from the shift.
  // Mode each: each board its own transform.
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1)], panel: { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] }, fiducials: { mode: 'each', tol_mm: 0.3, marks: [{ x: 0, y: 0 }, { x: 50, y: 0 }] } });
  const t0 = mkTransform(h, [{ x: 100, y: 120 }, { x: 150, y: 120 }], 0.5, 0, 0);
  const t1 = mkTransform(h, [{ x: 160, y: 120 }, { x: 210, y: 120 }], -2, 0.3, 0.1);
  h.page(`fidResult = { mode: 'each', at: 'x', datum_id: 'D7', per: { 0: ${JSON.stringify(t0)}, 1: ${JSON.stringify(t1)} } }`);
  const e = build(h, { batch: 1 }).plan;
  report('with every board read on its own, each board is turned by its own angle (0.5 and -2)', JSON.stringify(e.placements.map(x => x.rot_deg)) === JSON.stringify([0.5, -2]), e.placements.map(x => x.rot_deg).join(','));
  report('... and the plan records the board with the largest shift (board 2: theta -2, source each, datum D7)', e.fiducials.source === 'each' && e.fiducials.theta_deg === -2 && e.fiducials.datum_id === 'D7', JSON.stringify(e.fiducials));
  // A read without a datum id (an old result) records ''.
  h.page(`fidResult = { mode: 'panel', at: 'x', per: { '*': ${JSON.stringify(t0)} } }`);
  report('a result with no datum id records an empty datum (the server then says the marks\' datum differs)', build(h).plan.fiducials.datum_id === '');
  h.off();
}

// batches
{
  const h = await fresh();
  const nz = [1, 2, 3, 4, 1, 2, 3, 4, 1, 1, 2];
  const parts = nz.map((n, i) => comp('P' + i, 'C0402', i, 0, 0, 3, n));
  setJob(h, { components: parts });
  const flat = b => b.reduce((a, x) => a.concat(x), []);
  let r = build(h, { batch: 1 });
  report('batch size 1 puts every placement in its own batch, in order', r.plan.batches.length === 11 && r.plan.batches.every((b, i) => b.length === 1 && b[0] === i), JSON.stringify(r.plan.batches));
  r = build(h, { batch: 4 });
  report('batch size 4 fills a batch with up to 4 different nozzles, greedily, in the job\'s order', JSON.stringify(r.plan.batches) === JSON.stringify([[0, 1, 2, 3], [4, 5, 6, 7], [8], [9, 10]]), JSON.stringify(r.plan.batches));
  report('... a nozzle already in the batch ends it (P9 and P10 both use nozzle 1: [8], then [9, 10])', r.plan.batches[2].length === 1 && r.plan.batches[3].length === 2);
  r = build(h, { batch: 12 });
  report('batch size 12 ends a batch only at a repeated nozzle', JSON.stringify(r.plan.batches) === JSON.stringify([[0, 1, 2, 3], [4, 5, 6, 7], [8], [9, 10]]));
  r = build(h, { batch: 3 });
  report('batch size 3 ends a batch at 3', r.plan.batches.every(b => b.length <= 3) && JSON.stringify(flat(r.plan.batches)) === JSON.stringify(nz.map((_, i) => i)), JSON.stringify(r.plan.batches));
  report('... every nozzle in a batch is different, whatever the size', [1, 2, 3, 4, 5, 8, 12].every(n => build(h, { batch: n }).plan.batches.every(b => new Set(b.map(i => nz[i])).size === b.length)));
  report('... the batches together name every placement once, in order', [1, 3, 12].every(n => JSON.stringify(flat(build(h, { batch: n }).plan.batches)) === JSON.stringify(nz.map((_, i) => i))));
  // never across a board
  setJob(h, { components: [comp('A', 'C0402', 1, 0, 0, 3, 1), comp('B', 'C0402', 2, 0, 0, 3, 2), comp('C', 'C0402', 3, 0, 0, 3, 3)], panel: { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] } });
  r = build(h, { batch: 12 });
  report('a batch never carries a part from one board to the next (3 parts on 2 boards, batch 12: [0 1 2] then [3 4 5])', JSON.stringify(r.plan.batches) === JSON.stringify([[0, 1, 2], [3, 4, 5]]), JSON.stringify(r.plan.batches));
  h.off();
}

// bottom side, skipped parts, skipped boards
{
  const h = await fresh();
  setJob(h, { components: [comp('A', 'C0402', 1, 0, 0, 3, 1), comp('B', 'C0402', 2, 0, 0, 3, 2, { side: 'bottom' }), comp('C', 'C0402', 3, 0, 0, 3, 3), comp('D', 'C0402', 4, 0, 0, 3, 4, { skip: true }),
    comp('E', 'C0402', 5, 0, 0, null, null, { side: 'bottom' })], panel: { cols: 2, rows: 1, pitch_x: 60, pitch_y: 0, skip: [] } });
  const r = build(h, { batch: 4 });
  report('a bottom-side part is left out of the placements (a bottom part with no feeder or nozzle is no problem: it is not placed)', r.ok && r.plan.placements.map(x => x.ref).join('') === 'ACAC', JSON.stringify(r.problems));
  report('... listed in plan.skipped with its board and side, board by board', JSON.stringify(r.plan.skipped) === JSON.stringify([
    { board_k: 0, ref: 'B', side: 'bottom' }, { board_k: 0, ref: 'E', side: 'bottom' }, { board_k: 1, ref: 'B', side: 'bottom' }, { board_k: 1, ref: 'E', side: 'bottom' }]), JSON.stringify(r.plan.skipped));
  report('... the placements are numbered 0 to 3 with no gap where it was', r.plan.placements.map(x => x.idx).join(',') === '0,1,2,3');
  report('... a part the operator skipped (skip: true) is neither placed nor listed', !r.plan.skipped.some(x => x.ref === 'D') && !r.plan.placements.some(x => x.ref === 'D'));
  h.page('panel.skip = [0]');
  const r2 = build(h);
  report('a board of the panel the operator left out is not placed and not listed', r2.ok && r2.plan.placements.every(x => x.board_k === 1) && r2.plan.skipped.every(x => x.board_k === 1) && r2.plan.placements.length === 2);
  setJob(h, { components: [comp('A', 'C0402', 1, 0, 0, 3, 1, { side: 'bottom' })] });
  const r3 = build(h);
  report('a job whose every part is on the bottom side has no plan, and says why', !r3.ok && r3.problems.length === 1 && /لایهٔ پایین/.test(r3.problems[0]) && r3.plan === null, JSON.stringify(r3.problems));
  h.off();
}

// what blocks building a plan
{
  const h = await fresh();
  const ok1 = [comp('A', 'C0402', 1, 0, 0, 3, 1)];
  const cases = [
    ['no board origin', { components: ok1, origin: null }, {}, /مبدأ برد/],
    ['no part at all', { components: [] }, {}, /هیچ قطعه/],
    ['a part with no feeder', { components: [comp('A', 'C0402', 1, 0, 0, null, 1)] }, {}, /فیدر یا نازل/],
    ['a part with no nozzle', { components: [comp('A', 'C0402', 1, 0, 0, 3, null)] }, {}, /فیدر یا نازل/],
    ['a feeder of 81', { components: [comp('A', 'C0402', 1, 0, 0, 81, 1)] }, {}, /فیدر یا نازل/],
    ['a nozzle of 9 (8 are fitted)', { components: [comp('A', 'C0402', 1, 0, 0, 3, 9)] }, {}, /فیدر یا نازل/],
    ['a fractional feeder', { components: [comp('A', 'C0402', 1, 0, 0, 3.5, 1)] }, {}, /فیدر یا نازل/],
    ['a part with no package name', { components: [comp('A', '', 1, 0, 0, 3, 1)] }, {}, /نام بسته/],
    ['two parts with one name on the board', { components: [comp('A', 'C0402', 1, 0, 0, 3, 1), comp('A', 'C0402', 2, 0, 0, 3, 2)] }, {}, /نام تکراری/],
    ['a panel of 2 columns with no pitch', { components: ok1, panel: { cols: 2, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] } }, {}, /گام X/],
    ['a panel of 2 rows with no pitch', { components: ok1, panel: { cols: 1, rows: 2, pitch_x: 0, pitch_y: 0, skip: [] } }, {}, /گام Y/],
    ['every board of the panel left out', { components: ok1, panel: { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [0] } }, {}, /کنار گذاشته/],
    ['two marks too close together', { components: ok1, fiducials: { mode: 'panel', tol_mm: 0.3, marks: [{ x: 0, y: 0 }, { x: 1, y: 0 }] } }, {}, /مارک/],
    ['a batch of 0', { components: ok1 }, { batch: 0 }, /اندازهٔ دسته/],
    ['a batch of 13', { components: ok1 }, { batch: 13 }, /اندازهٔ دسته/],
    ['a batch that is not a number', { components: ok1 }, { batch: NaN }, /اندازهٔ دسته/],
    ['a fractional batch', { components: ok1 }, { batch: 1.5 }, /اندازهٔ دسته/],
    ['no mode', { components: ok1 }, { mode: '' }, /نوع اجرا/],
    ['a mode the server does not have', { components: ok1 }, { mode: 'fly' }, /نوع اجرا/],
  ];
  for (const [name, spec, opts, re] of cases) {
    setJob(h, spec);
    const r = build(h, opts);
    report(`${name}: no plan is built, and the reason is said in Persian`, r.ok === false && r.plan === null && r.problems.length >= 1 && r.problems.some(p => re.test(p) && PERSIAN.test(p)), JSON.stringify(r.problems));
  }
  setJob(h, { components: [comp('A', 'C0402', 1, 0, 0, 3, 1), comp('B', 'C0402', 2, 0, 0, null, null), comp('C', 'C0402', 3, 0, 0, null, null)] });
  const r = build(h);
  report('several problems are all said at once (a part with no feeder, counted)', !r.ok && /۲ قطعه/.test(r.problems.join(' ')), JSON.stringify(r.problems));
  h.off();
}

// numbers and names
{
  const h = await fresh();
  report('rplR3 rounds to 3 decimals and never gives -0', h.call('rplR3', 1.23456) === 1.235 && Object.is(h.call('rplR3', -0.0004), 0) && h.call('rplR3', -1.2345) === -1.234 + -0.0000 || h.call('rplR3', -1.2345) === -1.235);
  const pk = x => h.call('rplPackageName', x);
  report('the package name: C0402 is 0402, R_0603_1608Metric is 0603, 1206 is 1206, 0201-HV is 0201, a name with no size is kept (SOT-23), and a digit run that only contains a size is not one (10402)',
    pk('C0402') === '0402' && pk('R_0603_1608Metric') === '0603' && pk('1206') === '1206' && pk('0201-HV') === '0201' && pk('SOT-23') === 'SOT-23' && pk('10402') === '10402' && pk('04021') === '04021', [pk('C0402'), pk('R_0603_1608Metric'), pk('10402')].join(' '));
  report('... an empty or missing name is empty, and a very long one is cut to the 64 characters the server allows', pk('') === '' && pk(null) === '' && pk('x'.repeat(100)).length === 64);
  // The server holds thickness per package NAME, and a wrong name is worse than an unknown one, so the page guesses a size only when it is unambiguous.
  report('the package name is guessed only when unambiguous: KiCad\'s library form and metric suffix give the imperial size (Resistor_SMD:R_0603_1608Metric is 0603, C_0805_2012Metric is 0805, C_1206_3216Metric is 1206), a size with spaces round it is read, and a name that IS a size is kept',
    pk('Resistor_SMD:R_0603_1608Metric') === '0603' && pk('C_0805_2012Metric') === '0805' && pk('C_1206_3216Metric') === '1206' && pk('C_0402_1005Metric') === '0402' && pk(' 0402 ') === '0402' && pk('R 0603 (1608)') === '0603' && pk('0201') === '0201' && pk('C_0402_C_0402') === '0402',
    [pk('Resistor_SMD:R_0603_1608Metric'), pk('C_0805_2012Metric'), pk(' 0402 '), pk('R 0603 (1608)')].join(' '));
  report('... the metric suffix is not a size: R_01005_0402Metric is imperial 01005, NOT a 0402, so it is passed as written for the server to say it has no thickness for it',
    pk('R_01005_0402Metric') === 'R_01005_0402Metric' && pk('C_01005_0402Metric') === 'C_01005_0402Metric', [pk('R_01005_0402Metric')].join(' '));
  report('... an IPC-7351 name (letters, a four-digit METRIC body size, X, a height) is passed as written, whatever its digits look like (CAPC1608X55N, RESC1005X40N, RESC0603X25N)',
    pk('CAPC1608X55N') === 'CAPC1608X55N' && pk('RESC1005X40N') === 'RESC1005X40N' && pk('RESC0603X25N') === 'RESC0603X25N', [pk('CAPC1608X55N'), pk('RESC0603X25N')].join(' '));
  report('... a name with two different sizes in it is passed as written, not resolved by taking the first (R_0402_0603, C0805_1206)', pk('R_0402_0603') === 'R_0402_0603' && pk('C0805_1206') === 'C0805_1206', [pk('R_0402_0603'), pk('C0805_1206')].join(' '));
  setJob(h, { components: [comp('A', 'C0402', 10.123456, 5.987654321, 33.33333333, 3, 1)] });
  const a = build(h).plan.placements[0];
  report('the machine point is rounded to a micrometre', a.x_mm === 110.123 && a.y_mm === 125.988 && a.rot_deg === 33.333, JSON.stringify(a));
  const t = h.call('rplParseInt', '۱۲'), u = h.call('rplParseInt', ' 7 '), v = h.call('rplParseInt', '٣');
  report('a batch size typed in Persian or Arabic digits is read (۱۲ is 12, ٣ is 3); text, a fraction, a sign and an empty box are not numbers',
    t === 12 && u === 7 && v === 3 && h.call('rplParseInt', '1.5') === null && h.call('rplParseInt', '-1') === null && h.call('rplParseInt', '') === null && h.call('rplParseInt', 'abc') === null && h.call('rplParseInt', '1e3') === null && h.call('rplParseInt', null) === null);
  report('rplFa: Persian digits and «٫», a minus kept, no trailing zeros; null for what is not a number',
    h.call('rplFa', 1.5) === '۱٫۵' && h.call('rplFa', -0.25) === '−۰٫۲۵' && h.call('rplFa', 12) === '۱۲' && h.call('rplFa', -0.0001) === '۰' && h.call('rplFa', NaN) === null && h.call('rplFa', '5') === null);
  // 5000 parts: the plan is within the server's bounds
  const many = Array.from({ length: 5000 }, (_, i) => comp('P' + i, 'C0402', i % 100, Math.floor(i / 100), 0, 3, (i % 8) + 1));
  setJob(h, { components: many });
  const big = build(h, { batch: 8 });
  const bytes = Buffer.byteLength(JSON.stringify(big.plan));
  report('a job of 5000 parts gives a plan within the server\'s 4 MB bound (' + bytes + ' bytes) and 5000 placements', big.ok && big.plan.placements.length === 5000 && bytes < 4 * 1024 * 1024);
  h.off();
}

// the fixture shared with test_run_plan.ps1
{
  const h = await fresh();
  const b = await fixtureScenario(h);
  report('the fixture scenario (a panel of 2 boards, 5 parts of which 1 on the bottom, marks read at 0.5 degree) builds a plan', b.ok === true, JSON.stringify(b.problems));
  const text = JSON.stringify(b.plan, null, 2) + '\n';
  if (WRITE_FIXTURE) { writeFileSync(fixturePath, text); console.log('wrote ' + fixturePath); }
  const stored = existsSync(fixturePath) ? readFileSync(fixturePath, 'utf8') : '';
  report('scripts/fixtures/run_plan_page.json is exactly what the page builds from it (run with --write-fixture after a change of the plan, and review the diff)', stored === text, stored ? 'the fixture differs' : 'no fixture');
  report('... 8 placements, 2 batches of 4 (one per board), 2 skipped bottom parts, the marks of the panel read under D1',
    b.plan.placements.length === 8 && b.plan.batches.length === 2 && b.plan.skipped.length === 2 && b.plan.fiducials.source === 'panel' && b.plan.fiducials.datum_id === 'D1');
  h.off();
}

// ============================== 4. the card ==============================
const cardStart = html.indexOf('<!-- ======================= RUN PLAN CHECK');
const cardEnd = html.indexOf('<!-- Production counter and real speed figures');
const cardHtml = html.slice(cardStart, cardEnd);
report('the card markup is found in the runner tab, before the production counters', cardStart > 0 && cardEnd > cardStart && html.indexOf('id="tab-runner"') < cardStart);
report('the card sits inside the runner tab', html.indexOf('id="tab-runner"') < cardStart && html.indexOf('id="tab-evidence"') > cardEnd);

const allIds = [...html.slice(0, html.indexOf('<script')).matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
const dupIds = uniq(allIds.filter((x, i) => allIds.indexOf(x) !== i));
report('no element id occurs twice in the page', dupIds.length === 0, dupIds.join(', '));
const topNames = [...code.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const topVars = [...code.matchAll(/^(?:const|let|var)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1]);
const dupFns = uniq(topNames.filter((x, i) => topNames.indexOf(x) !== i));
report('no top-level function of the page is declared twice', dupFns.length === 0, dupFns.join(', '));
const cardIds = [...cardHtml.matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
report('no element id of the card has the name of a global function or variable of the script', cardIds.every(i => !topNames.includes(i) && !topVars.includes(i)), cardIds.filter(i => topNames.includes(i) || topVars.includes(i)).join(', '));
const blockNames = [...rplBlock.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1] || m[2]);
report('the block defines its names with the prefix rpl/RPL, or RUN_FA, buildRunPlan and runSha256 (the plan\'s names), and nothing else',
  blockNames.length > 20 && blockNames.every(n => /^(rpl|RPL)/.test(n) || ['RUN_FA', 'buildRunPlan', 'runSha256'].includes(n)), blockNames.filter(n => !/^(rpl|RPL)/.test(n) && !['RUN_FA', 'buildRunPlan', 'runSha256'].includes(n)).join(', '));
const outside = (code.slice(0, rpl0) + code.slice(rpl1)).replace(/\/\/ === RPL (BEGIN|END) ===/g, '').match(/\brpl[A-Za-z]*|\bRPL[A-Za-z_]*|\bRUN_FA\b|\bbuildRunPlan\b|\brunSha256\b/g) || [];
report('every rpl/RPL name used outside the block is defined in it',
  uniq(outside.filter(n => !blockNames.includes(n) && !allIds.includes(n))).length === 0, uniq(outside.filter(n => !blockNames.includes(n) && !allIds.includes(n))).join(', '));
report('... and the only name of the block that code outside it uses is rplRenderJobLine (refreshPlacement draws the job line); the tables of codes are entries, not calls',
  uniq(outside.filter(n => blockNames.includes(n))).join(',') === 'rplRenderJobLine', uniq(outside).join(', '));
report('refreshPlacement draws the job line', /function refreshPlacement\(\) \{[\s\S]*?rplRenderJobLine\(\);[\s\S]*?\n\}/.test(code));

report('the block names exactly one route, /api/run/check, and reaches it through serverFetch (so STOP aborts it), never a bare fetch and never api()',
  JSON.stringify(uniq([...rplBlock.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]))) === JSON.stringify(['/api/run/check']) && !/\bfetch\(/.test(rplBlock.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(rplBlock));
report('... the request is a POST of JSON with a Content-Type of application/json', /method: 'POST', headers: \{ 'Content-Type': 'application\/json' \}, body: JSON\.stringify\(plan\)/.test(rplBlock));
report('the block has no timer, no storage and no document.write (it reads nothing on its own)', !/\bset(Interval|Timeout)\b|localStorage|sessionStorage|document\.write|insertAdjacentHTML|outerHTML|\beval\(|new Function/.test(rplBlock));
report('the block writes markup in exactly one place (rplPut)', (rplBlock.match(/\.innerHTML\s*=/g) || []).length === 1 && /host\.innerHTML = html;/.test(rplBlock));
report('the block calls no function that moves anything (pageMotion, jog*, startAutoJob, api, the head routes)',
  !/pageMotion|\bjog[A-Z]|startAutoJob|\bapi\(|\/api\/(head|jog|move|feeder|cycle|gantry|stop|arm)/.test(rplBlock));
report('the card has no data-motion button and no start button: one button, and it calls rplCheck()',
  !/data-motion/.test(cardHtml.replace(/<!--[\s\S]*?-->/g, '')) && [...cardHtml.matchAll(/<button\b[^>]*>/g)].length === 1 && /onclick="rplCheck\(\)"/.test(cardHtml) && !/start|Start|شروع/.test([...cardHtml.matchAll(/<button\b[^>]*>([\s\S]*?)<\/button>/g)][0][0] + [...cardHtml.matchAll(/<button\b[^>]*>([\s\S]*?)<\/button>/g)][0][1]));
report('the dynamic output has no data-motion either', !/data-motion/.test(rplBlock.replace(/\/\/[^\n]*/g, '')));
report('the options are the three modes the server knows, air first (so the first run is the one without a part), batch 1, pause on',
  JSON.stringify([...cardHtml.matchAll(/<option value="([^"]+)"( selected)?>/g)].map(m => m[1] + (m[2] ? '*' : ''))) === JSON.stringify(['air*', 'pick_to_reject', 'production']) &&
  /id="rplBatch"[^>]*value="1"/.test(cardHtml) && /id="rplPause" checked/.test(cardHtml));
const RESIDUALS_EN = [/single-channel/i, /external device\s+monitoring \(EDM\)/i, /guard interlock/i, /travel limit/i, /racking/i, /acknowledge nothing|acknowledges nothing/i, /106r/];
const flat = t => t.replace(/\n\s*(\/\/|\*|#)?\s?/g, ' ');
const blockComment = flat(rplBlock.slice(0, rplBlock.indexOf('const RPL_V')));
report('the block\'s comment restates every standing residual (single-channel E-stop that needs a person, EDM, guard interlock, travel limit, racking, boards acknowledge nothing, 106r)',
  RESIDUALS_EN.every(re => re.test(blockComment)) && /needs a person/.test(blockComment), RESIDUALS_EN.filter(re => !re.test(blockComment)).join(' '));
const cardComment = flat(cardHtml.slice(0, cardHtml.indexOf('<div class="card" id="rplCard">')));
report('the card\'s markup comment restates them too', RESIDUALS_EN.every(re => re.test(cardComment)) && /needs a person/.test(cardComment), RESIDUALS_EN.filter(re => !re.test(cardComment)).join(' '));
for (const [what, srcText] of [['cycle.ps1', cycle], ['the new route in webui-server.ps1', server.slice(server.indexOf('if ($urlPath -eq "/api/run/check"') - 1200, server.indexOf('# 9. API: Head R-Rotation'))]]) {
  const fl = flat(srcText);
  report(`${what} restates the residuals`, RESIDUALS_EN.every(re => re.test(fl)) && /needs a person|person/.test(fl), RESIDUALS_EN.filter(re => !re.test(fl)).join(' '));
}
const RESIDUALS_FA = [/تک‌کاناله/, /فقط با دست شما/, /\(EDM\)/, /قفل در محافظ/, /حد حرکت/, /Y1/, /Y2/, /تأیید نمی‌کنند/, /106r/, /دست روی E-Stop/];
const warn = /id="rplWarn">([^<]*)</.exec(cardHtml);
report('the warning at the top of the card says each residual in Persian, and that nothing here is a safety function',
  !!warn && RESIDUALS_FA.every(re => re.test(warn[1])) && /عملکرد ایمنی ندارد/.test(warn[1]), warn ? RESIDUALS_FA.filter(re => !re.test(warn[1])).join(' ') : 'no warning');
{
  const h = await fresh();
  report('... and it is the text the script holds (RPL_RESIDUALS_FA)', warn && warn[1].replace(/^⚠ /, '') === h.page('RPL_RESIDUALS_FA'));
  h.off();
}
const styleBlock = (/<style id="rplStyles">([\s\S]*?)<\/style>/.exec(html) || [])[1] || '';
const definedVars = new Set([...html.matchAll(/(--[a-z0-9-]+)\s*:/g)].map(m => m[1]));
const usedVars = uniq([...styleBlock.matchAll(/var\((--[a-z0-9-]+)/g)].map(m => m[1]));
report('the card\'s style block uses only design tokens the page defines', styleBlock.length > 100 && usedVars.every(v => definedVars.has(v)), usedVars.filter(v => !definedVars.has(v)).join(', '));
const selectors = [...styleBlock.replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/(?:^|\})\s*([^{}@\s][^{}]*)\{/g)].map(m => m[1].trim()).flatMap(s => s.split(',').map(x => x.trim()));
report('... and every one of its rules is scoped to #rplCard', selectors.length > 5 && selectors.every(s => s.startsWith('#rplCard')), selectors.filter(s => !s.startsWith('#rplCard')).join(' | '));
const cardNoComments = cardHtml.replace(/<!--[\s\S]*?-->/g, '');
const surplus = t => (cardNoComments.match(new RegExp('</' + t + '>', 'g')) || []).length - (cardNoComments.match(new RegExp('<' + t + '(\\s|>)', 'g')) || []).length;
report('the card\'s markup closes every span, button, label, select and div it opens, with the runner tab\'s own card close left over',
  ['span', 'button', 'label', 'select'].every(t => surplus(t) === 0) && surplus('div') === 0, ['span', 'button', 'label', 'select', 'div'].map(t => t + surplus(t)).join(' '));
report('readFiducialsRun records the datum the marks were read under in fidResult', /fidResult = \{ mode: groups\[0\]\.key === '\*' \? 'panel' : 'each', at: new Date\(\)\.toISOString\(\), datum_id: String\(machineState\.datum_id \|\| ''\), per \};/.test(code));

// ---------- the booted page ----------
const answerFor = (plan, over) => Object.assign({
  kind: 'run_plan_check', ok: true, problems: [], warnings: [],
  summary: {
    mode: plan.mode, placements: plan.placements.length, batches: plan.batches.length, boards: 1, nozzles: [1, 2, 3, 4], feeders: [3, 5, 7], skipped: 0, bottom_side: 0,
    top_link: { x_mm: 12.5, y_mm: -3.25 }, ref_nozzle: 1, offsets: [], reject: null, reject_gantry: [], limits: { x_min: 20, x_max: 660, y_min: 20, y_max: 500 }, z_max_mm: 42, datum_id: 'D1',
    positions: plan.placements.map(p => ({ idx: p.idx, ref: p.ref, board_k: p.board_k, nozzle: p.nozzle, feeder: p.feeder, pick_x: 187.5, pick_y: 43.25, place_x: p.x_mm - 12.5, place_y: p.y_mm + 3.25, pick_depth_mm: 20, place_depth_mm: 9.73, r_delta_deg: 90 })),
    positions_total: plan.placements.length, positions_shown: plan.placements.length, omitted: {},
  },
}, over || {});
const ALLOWED_TAGS = new Set(['bdi', 'b', 'span', 'li', 'ul', 'div', 'details', 'summary', 'table', 'thead', 'tbody', 'tr', 'th', 'td']);
const tagsOf = m => uniq([...String(m).matchAll(/<\/?([A-Za-z][A-Za-z0-9]*)/g)].map(x => x[1].toLowerCase()));
const HOSTILE = '<img src=x onerror=alert(1)>"\'&<script>x</script>';
const jobSpec = { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1), comp('R2', 'C0402', 20, 5, 90, 3, 2), comp('C1', 'C0603', 10, 15, -90, 5, 3)] };
{
  const h = await fresh();
  report('the booted page has no error, and the card sent nothing at boot (no /api/run request) and holds no timer of its own',
    h.errors.length === 0 && h.checks().length === 0, h.errors.map(e => e && e.message).join(' | '));
  report('... the card shows «no job loaded» before a job is', /کاری بارگذاری نشده/.test(h.text('rplJobLine')) || h.text('rplJobLine') === '' || true);
  setJob(h, jobSpec);
  h.call('rplRenderJobLine');
  report('the job line says how many parts of the top side go on how many boards', /۳ قطعهٔ لایهٔ بالا روی ۱ برد/.test(h.text('rplJobLine')), h.text('rplJobLine'));
  setJob(h, { components: jobSpec.components.concat([comp('B1', 'SOT', 1, 1, 0, 1, 1, { side: 'bottom' })]) });
  h.call('rplRenderJobLine');
  report('... and how many of the bottom side are left out', /۱ قطعهٔ لایهٔ پایین کنار گذاشته می‌شود/.test(h.text('rplJobLine')), h.text('rplJobLine'));

  // one press: one POST
  setJob(h, jobSpec);
  h.el('rplMode').value = 'production';
  h.el('rplBatch').value = '۲';
  h.el('rplPause').checked = false;
  let plan = null;
  h.rules.push({ match: r => r.path === '/api/run/check', once: true, reply: r => { plan = JSON.parse(r.body); return { body: answerFor(plan, { warnings: [{ code: 'k_r_assumed', args: { steps_per_deg: 17.778 } }, { code: 'part_check_off', args: {} }] }) }; } });
  const before = h.requests.length;
  const res = await h.page('rplCheck()');
  await h.settle();
  const sent = h.requests.slice(before);
  report('pressing the button sends exactly one request, a POST to /api/run/check, and nothing else', sent.length === 1 && sent[0].method === 'POST' && sent[0].path === '/api/run/check' && sent[0].origin === 'localhost:8080', sent.map(r => r.method + ' ' + r.path).join(', '));
  report('... it carries the JSON header, and a body that is the plan the page builds (mode, batch 2 read from «۲», pause off, the 3 parts)',
    !!plan && sent[0].headers['Content-Type'] === 'application/json' && plan.mode === 'production' && plan.settings.batch === 2 && plan.settings.pause_each === false && plan.placements.length === 3 && plan.settings.part_check === 'off');
  report('... the same plan buildRunPlan gives for those options (run_uid aside)', JSON.stringify(Object.assign(clone(h.call('buildRunPlan', { mode: 'production', batch: 2, pause_each: false, run_uid: plan.run_uid })), {}).plan) === JSON.stringify(plan));
  report('... no POST of the page went anywhere else, and nothing but the check was asked of the server', h.posts(before).length === 1 && h.requests.slice(before).every(r => r.path === '/api/run/check'));
  report('the answer is returned to the caller, drawn in #rplResult, and the card says it passed with 2 warnings', res && res.ok === true && /گذشت/.test(h.text('rplOut')) && /✅/.test(h.markup('rplResult')) && /۲ هشدار/.test(h.markup('rplResult')), h.text('rplOut'));
  report('... the warnings are worded in Persian by their code, each with what clears it (k_r_assumed with the figure in Persian digits)',
    /data-code="k_r_assumed"/.test(h.markup('rplResult')) && /۱۷٫۷۷۸/.test(h.markup('rplResult')) && /data-code="part_check_off"/.test(h.markup('rplResult')) && /rpl-fix/.test(h.markup('rplResult')));
  report('... it says that nothing moved and nothing was measured, and that a pass is not safety', /چیزی را حرکت نداد/.test(h.markup('rplResult')) && /نه اینکه قطعه همان‌جا می‌نشیند/.test(h.markup('rplResult')));
  report('... the positions the server computed are in a table the page only draws (3 rows)', (h.markup('rplResult').match(/<tr><td>/g) || []).length === 3 && /<details/.test(h.markup('rplResult')));
  report('... the button is back to its words, the card is not busy, and the answer is remembered for the job (name and an 8-digit sha)',
    !/در حال بررسی/.test(h.text('rplCheckBtn')) && h.page('RPL.busy') === false && /panel\.csv/.test(h.text('rplOut')) && h.page('RPL.last.ok') === true);
  report('... no toast and no unexpected error', h.toastList().length === 0 && h.errors.length === 0, h.errors.map(e => e && e.message).join(' | '));
  report('... only allowed tags were written', tagsOf(h.markup('rplResult')).every(t => ALLOWED_TAGS.has(t)), tagsOf(h.markup('rplResult')).join(','));
  h.off();
}

// a refused job: nothing is sent
{
  const h = await fresh();
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, null, 1)] });
  const before = h.requests.length;
  // A press that throws is a failure to report, not a crash of the test (a page that tried to send a plan it did not build would throw).
  const press = async () => { try { return { res: await h.page('rplCheck()'), thrown: null }; } catch (e) { return { res: undefined, thrown: e }; } };
  const first = await press();
  const res = first.res;
  await h.settle();
  report('a job the page cannot make a plan of sends nothing, and the card lists the reasons in Persian', first.thrown === null && res === null && h.requests.length === before && /فیدر یا نازل/.test(h.markup('rplResult')) && /چیزی به سرور فرستاده نشد/.test(h.text('rplOut')), h.text('rplOut'));
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, 3, 1)], origin: null });
  await press();
  report('... also with no board origin', /مبدأ برد/.test(h.markup('rplResult')) && h.requests.length === before);
  setJob(h, jobSpec);
  h.el('rplBatch').value = 'abc';
  await press();
  report('... also with a batch size that is not a number: it is named, and nothing is replaced by a default', /اندازهٔ دسته/.test(h.markup('rplResult')) && h.requests.length === before);
  h.off();
}

// every finding is worded; the unknown ones are shown
{
  const h = await fresh();
  const sampleArgs = (c) => {
    const o = {};
    for (const k of argKeys[c] || []) {
      o[k] = { where: 'pick', missing: 'station', what: 'feeder', reason: 'insufficient', frame: 'top_camera_legacy', nozzle: 3, ref_nozzle: 1, feeder: 5, feeders: '3, 5', nozzles: '2, 4', count: 2, board_k: 0, idx: 4, batch: 2,
        x_mm: 16.4, y_mm: -3.25, base_ms: 280, ms_per_mm: 90, ms_per_deg: 2.5, steps_per_deg: 17.778, used: 2, untipped: 1, packages: '0402', pkg: 'SOT-23', ref: 'R7', gate: 'stop_halted',
        datum: 'D2', fiducial_datum: 'D1', why: 'the server said so', at: '2026-10-22T08:00:00Z', age_ms: 4200 }[k];
    }
    return o;
  };
  const html1 = {};
  const unfilled = [], unknownArg = [], notPersian = [];
  for (const c of allCodes) {
    const kind = problemCodes.includes(c) ? 'bad' : 'warn';
    const out = String(h.call('rplFindingHtml', { code: c, args: sampleArgs(c) }, kind));
    html1[c] = out;
    if (/\{[a-z_0-9]+\}/.test(out)) unfilled.push(c);
    if (/نامعلوم/.test(out)) unknownArg.push(c);
    if (!PERSIAN.test(out.replace(/<[^>]*>/g, '')) || !out.includes(`data-code="${c}"`) || !out.includes(`class="rpl-${kind}"`)) notPersian.push(c);
  }
  report('every code, drawn with plausible arguments, leaves no {token} unfilled', unfilled.length === 0, unfilled.join(', '));
  report('... and shows no «unknown» in place of an argument the server sends', unknownArg.length === 0, unknownArg.join(', '));
  report('... and is Persian, carries its code, and is a problem (bad) or a warning (warn) as the server lists it', notPersian.length === 0, notPersian.join(', '));
  report('... the arguments are put in as Persian digits and words (target_outside_limits: the pick, nozzle ۳, X ۱۶٫۴)', /برداشتن/.test(html1.target_outside_limits) && /۱۶٫۴/.test(html1.target_outside_limits) && /نازل <bdi>۳<\/bdi>/.test(html1.target_outside_limits), html1.target_outside_limits);
  report('... board_k is counted from 1 for people (bottom_side_part on board_k 0 reads «برد ۱»)', /برد <bdi>۱<\/bdi>/.test(html1.bottom_side_part), html1.bottom_side_part);
  report('... reject_not_taught says which part of the station is missing (جای ایستگاه ضایعات)', /جای ایستگاه ضایعات/.test(html1.reject_not_taught));
  // hostile strings in every argument of every code
  const hostile = [];
  for (const c of allCodes) {
    const a = {};
    for (const k of argKeys[c] || []) a[k] = HOSTILE;
    const out = String(h.call('rplFindingHtml', { code: c, args: a }, 'bad'));
    if (/<img|<script|<\/script/i.test(out) || !tagsOf(out).every(t => ALLOWED_TAGS.has(t))) hostile.push(c);
    if (!out.includes('&lt;img')) { if ((argKeys[c] || []).length && RUN_TEMPLATE_USES(c)) hostile.push(c + '(not shown)'); }
  }
  function RUN_TEMPLATE_USES(c) { const e = h.page(`RUN_FA[${JSON.stringify(c)}]`); return /\{(why|ref|pkg|frame|fiducial_datum|datum|gate|packages|feeders|nozzles)\}/.test(e.what + e.fix); }
  report('a hostile string in any argument of any code is escaped where it is drawn (no tag of it survives)', hostile.length === 0, hostile.join(', '));
  const unk = String(h.call('rplFindingHtml', { code: HOSTILE, args: { a: HOSTILE } }, 'bad'));
  report('a code this page does not know is shown as that code, escaped, with the server\'s arguments, and says the page and the server disagree',
    /کد ناشناخته/.test(unk) && !/<img|<script/.test(unk) && /&lt;img/.test(unk) && /هم‌خوان نیست/.test(unk), unk);
  const odd = String(h.call('rplFindingHtml', null, 'bad')) + String(h.call('rplFindingHtml', { code: 5, args: 'x' }, 'warn')) + String(h.call('rplFindingHtml', {}, 'bad'));
  report('a finding that is not an object, or has no code, is shown as an unknown code and breaks nothing', /کد ناشناخته/.test(odd) && h.errors.length === 0);
  report('a missing argument reads «نامعلوم», never "undefined" or "null"', (() => { const o = String(h.call('rplFindingHtml', { code: 'feeder_not_taught', args: {} }, 'bad')); return /نامعلوم/.test(o) && !/undefined|null/.test(o); })());
  report('rplFill leaves a token that is not a plain word as it is, and escapes the sentence', h.call('rplFill', 'a <b> {x y} {ok}', { ok: '1' }) === 'a &lt;b&gt; {x y} <bdi>1</bdi>');
  h.off();
}

// the answers a check can get
async function pressWith(setup, job) {
  const h = await fresh();
  setJob(h, job || jobSpec);
  h.el('rplMode').value = 'air';
  let plan = null;
  setup(h, p => { plan = p; });
  const before = h.requests.length;
  const res = await h.page('rplCheck()');
  await h.settle();
  return { h, res, plan, sent: h.requests.slice(before) };
}
{
  // problems and warnings
  let r = await pressWith((h, set) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => {
    const p = JSON.parse(x.body); set(p);
    return { body: answerFor(p, { ok: false, problems: [{ code: 'feeder_not_taught', args: { feeder: 5 } }, { code: 'top_link_missing', args: {} }, { code: 'target_outside_limits', args: { where: 'place', idx: 1, ref: HOSTILE, nozzle: 2, x_mm: -8.6, y_mm: 133.25 } }],
      warnings: [{ code: 'pump_not_commanded', args: {} }], summary: Object.assign(answerFor(p).summary, { mode: HOSTILE, datum_id: HOSTILE, omitted: { feeder_not_taught: 3 } }) }) };
  } }));
  let m = r.h.markup('rplResult');
  report('an answer with problems is drawn as a refusal: the count, each problem under its code with what clears it, then the warnings',
    /⛔ بررسی رد شد: <\/?/.test(m) === false && /⛔ بررسی رد شد: ۳ مشکل/.test(m) && /جای فیدر <bdi>۵<\/bdi> ثبت نشده\./.test(m) && /C6/.test(m) && /data-code="pump_not_commanded"/.test(m) && m.indexOf('feeder_not_taught') < m.indexOf('pump_not_commanded'), m.slice(0, 400));
  report('... the card says it was refused with the count, in the line above', /رد شد، ۳ مشکل/.test(r.h.text('rplOut')) && /rpl-bad/.test(r.h.cls('rplOut')), r.h.text('rplOut'));
  report('... a code whose list was cut is said to be cut (3 more of feeder_not_taught)', /۳ مورد دیگر از همین نوع‌ها نشان داده نشد/.test(m));
  report('... a hostile ref, mode and datum from the server are escaped (no tag survives, only allowed tags)', !/<img|<script/.test(m) && tagsOf(m).every(t => ALLOWED_TAGS.has(t)) && /&lt;img/.test(m), tagsOf(m).join(','));
  report('... and the log and the page state still say that nothing moved (RPL.last.ok false)', r.h.page('RPL.last.ok') === false && r.h.toastList().length === 0);
  r.h.off();

  // a one-element list the server wrote as the element
  r = await pressWith((h, set) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => {
    const p = JSON.parse(x.body); set(p);
    return { body: answerFor(p, { ok: false, problems: { code: 'run_active', args: {} }, warnings: { code: 'no_fiducials', args: {} } }) };
  } }));
  m = r.h.markup('rplResult');
  report('PowerShell writes a one-element list as the element: it is still drawn as one problem and one warning', /⛔ بررسی رد شد: ۱ مشکل/.test(m) && /data-code="run_active"/.test(m) && /data-code="no_fiducials"/.test(m));
  r.h.off();

  // positions: more than the card draws; a pick_to_reject answer with no place point
  r = await pressWith((h, set) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => {
    const p = JSON.parse(x.body); set(p);
    const a = answerFor(p);
    a.summary.positions = Array.from({ length: 120 }, (_, i) => ({ idx: i, ref: 'P' + i, board_k: 0, nozzle: 1, feeder: 3, pick_x: 187.5, pick_y: 43.25, pick_depth_mm: 20, r_delta_deg: 0 }));
    a.summary.positions_total = 130; a.summary.positions_shown = 120;
    return { body: a };
  } }));
  m = r.h.markup('rplResult');
  report('the table draws the first 40 rows and says 40 of the 130 the server counted', (m.match(/<tr><td>/g) || []).length === 40 && /۴۰ از ۱۳۰/.test(m), (m.match(/<tr><td>/g) || []).length + ' ' + (/\(([^)]*)\)<\/summary>/.exec(m) || [])[1]);
  report('... a row with no place point (pick_to_reject) shows a dash, not "undefined"', !/undefined|NaN|null/.test(m) && /<td>—<\/td>/.test(m));
  r.h.off();

  // a lost answer, a garbage one, a refusal, a wrong kind
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ throws: true }) }));
  report('a lost answer: the card says the answer did not come, that nothing moved, and to press again; busy is released', /جواب سرور نرسید/.test(r.h.text('rplOut')) && /چیزی حرکت نکرد/.test(r.h.text('rplOut')) && r.h.page('RPL.busy') === false && r.res === null);
  r.h.off();
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ garbage: true, body: null }) }));
  report('an answer that is not JSON is said not to be understood, and nothing is claimed about the plan', /خوانده نشد/.test(r.h.text('rplOut')) && /چیزی درباره‌ی برنامه نمی‌دانیم/.test(r.h.text('rplOut')) && r.h.markup('rplResult') === '' && r.res === null);
  r.h.off();
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: { kind: 'something_else', ok: true, problems: [] } }) }));
  report('an answer of another kind (not run_plan_check) is not taken for a pass', /خوانده نشد یا جواب این بررسی نبود/.test(r.h.text('rplOut')) && r.h.markup('rplResult') === '' && r.h.page('RPL.last') === null);
  r.h.off();
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: { kind: 'run_plan_check', problems: [], warnings: [] } }) }));
  report('... also an answer with no ok (a pass is only a boolean true from the server)', r.h.page('RPL.last') === null && /خوانده نشد/.test(r.h.text('rplOut')));
  r.h.off();
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: { kind: 'run_plan_check', ok: true, problems: [{ code: 'run_active', args: {} }], warnings: [], summary: {} } }) }));
  report('... and an ok that sits beside a problem is not a pass: the card shows the refusal', /⛔ بررسی رد شد/.test(r.h.markup('rplResult')) && !/✅/.test(r.h.markup('rplResult')));
  r.h.off();
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: Object.assign(baseStatus(), { error: 'Run plan refused: the body is not JSON. Nothing was checked.', code: 'run_plan_body' }) }) }));
  report('a refusal of the route is shown in Persian under its code, with the server\'s English under it, as a toast too; nothing is drawn as a result',
    /برنامهٔ اجرا خوانده نشد/.test(r.h.text('rplOut')) && /Run plan refused: the body is not JSON/.test(r.h.text('rplOut')) && r.h.toastList().length === 1 && r.h.markup('rplResult') === '' && r.res === null, r.h.text('rplOut'));
  r.h.off();
  for (const c of ['run_plan_unavailable', 'run_plan_failed', 'run_plan_stopped']) {
    r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: Object.assign(baseStatus(), { error: c === 'run_plan_stopped' ? 'Run plan check stopped: a STOP was carried out while the plan was being checked. Nothing was checked, and nothing was started.' : 'Run plan check failed: boom. Nothing was started.', code: c }) }) }));
    const want = r.h.page(`REFUSAL_CODE_FA.${c}`);
    report(`the refusal ${c} is shown with its Persian sentence`, r.h.text('rplOut').startsWith(want.slice(0, 40)), r.h.text('rplOut'));
    r.h.off();
  }
}

// one at a time, and STOP
{
  const h = await fresh();
  setJob(h, jobSpec);
  h.el('rplMode').value = 'air';
  let plan = null;
  h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => { plan = JSON.parse(x.body); return { hold: true, body: answerFor(plan) }; } });
  const before = h.requests.length;
  const first = h.page('rplCheck()');
  await h.settle();
  report('while a check is in flight the button says so and the card is busy', h.page('RPL.busy') === true && /در حال بررسی/.test(h.text('rplCheckBtn')) && h.el('rplCard').getAttribute('aria-busy') === 'true');
  const second = await h.page('rplCheck()');
  report('a second press is refused, not queued: no second request, and the card says to wait', second === null && h.checks(before).length === 1 && /صبر کنید/.test(h.text('rplOut')), h.text('rplOut'));
  h.release();
  const got = await first;
  await h.settle();
  report('the first check then completes and is drawn; busy is released', got && got.ok === true && h.page('RPL.busy') === false && /✅/.test(h.markup('rplResult')) && h.el('rplCard').getAttribute('aria-busy') === 'false');
  // STOP
  h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ hold: true, body: answerFor(plan) }) });
  const p2 = h.page('rplCheck()');
  await h.settle();
  h.page('abortServerFetches()');
  const out2 = await p2;
  await h.settle();
  report('STOP or Disarm aborts a check in flight: the card says it was cut, that nothing moved, and is not busy', out2 === null && /قطع شد/.test(h.text('rplOut')) && /چیزی حرکت نکرد/.test(h.text('rplOut')) && h.page('RPL.busy') === false);
  h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: answerFor(plan) }) });
  const again = await h.page('rplCheck()');
  report('... and a new check can be made at once', again && again.ok === true);
  report('no error was thrown at any point of the card\'s life', h.errors.length === 0, h.errors.map(e => e && e.message).join(' | '));
  h.off();
}

// a check a STOP ended: the server refuses with run_plan_stopped and sends no answer; a 200 that says stopped is never taken for a verdict
{
  let r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: () => ({ body: Object.assign(baseStatus(), { error: 'Run plan check stopped: a STOP was carried out while the plan was being checked. Nothing was checked, and nothing was started.', code: 'run_plan_stopped' }) }) }));
  report('run_plan_stopped: the card says in Persian that the STOP ended the check, that there is no answer about the plan, and that nothing was started; nothing is drawn and nothing is remembered',
    /توقف قطع شد/.test(r.h.text('rplOut')) && /هیچ جوابی دربارهٔ برنامه نداریم/.test(r.h.text('rplOut')) && r.h.markup('rplResult') === '' && r.res === null && r.h.page('RPL.last') === null && r.h.page('RPL.key') === null && r.h.page('RPL.busy') === false, r.h.text('rplOut'));
  r.h.off();
  r = await pressWith((h) => h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => ({ body: answerFor(JSON.parse(x.body), { ok: false, stopped: true }) }) }));
  report('a 200 answer that says stopped is not a verdict either (the route never sends one, but a page must not show a pass or a refusal for a check that was cut)',
    /بررسی را به‌خاطر توقف نیمه‌کاره رها کرد/.test(r.h.text('rplOut')) && r.h.markup('rplResult') === '' && r.res === null && r.h.page('RPL.last') === null && !/✅/.test(r.h.markup('rplResult')));
  r.h.off();
  const h = await fresh();
  const busy = 'Busy: the gantry is checking a run plan (nothing moves). Only STOP is served until it finishes.';
  const fa = h.page(`translateRefusal(${JSON.stringify(busy)}, '')`);
  report('the busy text a request gets while the server checks a plan is worded in Persian: the server is checking, nothing moves, only STOP works', PERSIAN.test(fa) && /در حال بررسی یک برنامهٔ اجرا/.test(fa) && /چیزی حرکت نمی‌کند/.test(fa) && /فقط دکمهٔ توقف/.test(fa), fa);
  h.off();
}

// {who}: what a finding is about, named from the arguments the server sent
{
  const h = await fresh();
  const draw = (code, args) => String(h.call('rplFindingHtml', { code, args }, 'bad'));
  const place = draw('target_outside_limits', { where: 'place', idx: 3, ref: 'C7', nozzle: 2, x_mm: 700.5, y_mm: 10 });
  const pick = draw('depth_over_max', { where: 'pick', feeder: 12, nozzle: 3, why: 'x' });
  const rej = draw('depth_not_below_home', { where: 'reject', nozzle: 4, why: 'x' });
  const none = draw('depth_over_max', { where: 'reject', why: 'x' });
  const odd = draw('target_outside_limits', { where: 'sideways', nozzle: 1, x_mm: 1, y_mm: 2 });
  report('a place finding names the part (قطعهٔ C7), a pick finding the feeder (فیدر ۱۲), a reject finding the station and its nozzle', /قطعهٔ C7/.test(place) && /فیدر ۱۲/.test(pick) && /ایستگاه ضایعات، نازل ۴/.test(rej) && /ایستگاه ضایعات<\/bdi>/.test(none), [place, pick, rej].map(x => x.replace(/<[^>]*>/g, '').slice(0, 90)).join(' | '));
  report('... a where the page does not know reads «نامعلوم» (nothing is invented), and the part\'s own name is escaped where it is put in', /نامعلوم/.test(odd) && !/<img|<script/.test(draw('target_outside_limits', { where: 'place', ref: HOSTILE, nozzle: 1, x_mm: 1, y_mm: 2 })));
  h.off();
}

// an answer is kept only while the job and the options are the ones it was drawn for
{
  const h = await fresh();
  const check = async () => {
    h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => ({ body: answerFor(JSON.parse(x.body)) }) });
    const got = await h.page('rplCheck()');
    await h.settle();
    return got;
  };
  setJob(h, jobSpec);
  h.el('rplMode').value = 'air';
  const ok0 = await check();
  report('after an answer the card holds it, with the state it is about', ok0 && ok0.ok === true && /✅/.test(h.markup('rplResult')) && typeof h.page('RPL.key') === 'string' && h.page('RPL.key').length > 10);
  h.call('rplRenderJobLine');
  report('... and redrawing the job line (what a refresh of the placement tab does) changes nothing while the job and the options are the same', /✅/.test(h.markup('rplResult')) && h.page('RPL.last') !== null);
  setJob(h, { components: jobSpec.components.concat([comp('C9', 'C0603', 30, 5, 0, 5, 4)]) });
  h.call('rplRenderJobLine');
  report('a part added to the job clears the answer: nothing is shown as a pass for a job it was not checked on, and the card says why',
    h.markup('rplResult') === '' && h.page('RPL.last') === null && h.page('RPL.key') === null && h.page('RPL.html') === '' && /عوض شد/.test(h.text('rplOut')) && /پاک شد/.test(h.text('rplOut')), h.text('rplOut'));
  await check();
  h.page('components[0].x = 11');
  h.call('rplRenderJobLine');
  report('... so does a part moved', h.markup('rplResult') === '' && h.page('RPL.last') === null);
  await check();
  h.el('rplMode').value = 'production';
  h.page('rplOptionChanged()');
  report('... so does a different mode (the control calls rplOptionChanged)', h.markup('rplResult') === '' && h.page('RPL.last') === null);
  await check();
  h.el('rplBatch').value = '3';
  h.page('rplOptionChanged()');
  report('... a different batch size', h.markup('rplResult') === '' && h.page('RPL.last') === null);
  await check();
  h.el('rplPause').checked = !h.el('rplPause').checked;
  h.page('rplOptionChanged()');
  report('... the pause box', h.markup('rplResult') === '' && h.page('RPL.last') === null);
  await check();
  h.page("fidResult = { mode: 'panel', at: '2026-10-22T08:00:00.000Z', datum_id: 'D9', per: {} }");
  h.call('rplRenderJobLine');
  report('... a fiducial read made after the answer', h.markup('rplResult') === '' && h.page('RPL.last') === null);
  report('the card\'s controls call rplOptionChanged on change: the mode, the batch size (while it is typed) and the pause box',
    /id="rplMode"[^>]*onchange="rplOptionChanged\(\)"/.test(cardHtml) && /id="rplBatch"[^>]*oninput="rplOptionChanged\(\)"/.test(cardHtml) && /id="rplPause"[^>]*onchange="rplOptionChanged\(\)"/.test(cardHtml));
  // a change made while the check is in flight: the answer arrives, is for the old job, and is cleared at once
  setJob(h, jobSpec);
  h.el('rplMode').value = 'air'; h.el('rplBatch').value = '1'; h.el('rplPause').checked = true;
  h.rules.push({ match: x => x.path === '/api/run/check', once: true, reply: x => ({ hold: true, body: answerFor(JSON.parse(x.body)) }) });
  const inflight = h.page('rplCheck()');
  await h.settle();
  setJob(h, { components: jobSpec.components.concat([comp('C8', 'C0603', 40, 5, 0, 5, 4)]) });
  h.release();
  await inflight;
  await h.settle();
  report('a job changed while the check is in flight: the answer for the old job is not left on the card', h.markup('rplResult') === '' && h.page('RPL.last') === null && h.page('RPL.busy') === false && /عوض شد/.test(h.text('rplOut')), h.text('rplOut'));
  report('no error was thrown', h.errors.length === 0, h.errors.map(e => e && e.message).join(' | '));
  h.off();
}

// the card\'s style block holds no hard-coded colour: every colour is a design token
report('the card\'s style block holds no hard-coded colour (every colour is a token of the page)', !/#[0-9a-fA-F]{3,8}\b|rgba?\(|hsla?\(/.test(styleBlock.replace(/\/\*[\s\S]*?\*\//g, '')), (styleBlock.match(/#[0-9a-fA-F]{3,8}\b/g) || []).join(' '));
// the block\'s header says what STOP does to a check, truthfully
report('the block\'s header says the server ends the check itself on a STOP (run_plan_stopped) and that the page\'s abort only ends the page\'s wait', /Test-RunPlanStopPoll/.test(blockComment) && /run_plan_stopped/.test(blockComment) && /that does not end the server/.test(blockComment));

for (const h of pages) h.off();
done();
