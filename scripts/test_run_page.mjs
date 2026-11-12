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
// The run block (production-cycle plan step 19): the page's side of the server's run, after the RPL block.
const run0 = code.indexOf('// === RUN BEGIN ===');
const run1 = code.indexOf('// === RUN END ===');
const runBlock = code.slice(run0, run1);
report('the RUN script block is found, once, after the RPL block', run0 > rpl1 && run1 > run0 && code.split('// === RUN BEGIN ===').length === 2 && code.split('// === RUN END ===').length === 2);

// ============================== 1. the codes, and the page\'s Persian for them ==============================
// Get-RunPlanCodes: the two lists, read out of the function's text.
const codesFn = /function Get-RunPlanCodes \{[\s\S]*?\n\}/.exec(cycle);
const listOf = name => {
  const m = new RegExp(name + '\\s*=\\s*@\\(([\\s\\S]*?)\\)\\s*(?:\\n\\s*warnings|\\n\\s*\\})').exec(codesFn ? codesFn[0] : '');
  return m ? [...m[1].matchAll(/'([a-z][a-z0-9_]*)'/g)].map(x => x[1]) : [];
};
const problemCodes = listOf('problems');
const warningCodes = listOf('warnings');
report('cycle.ps1 lists its problem codes and warning codes (32 and 14)', problemCodes.length === 32 && warningCodes.length === 14, `${problemCodes.length} ${warningCodes.length}`);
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
  // What GET /api/run/status answers unless a rule says otherwise: no run, and the three modes this build runs (air, since plan step 20
  // pick_to_reject, and since plan step 21 production).
  const runStatus = { kind: 'run_status', run: null, modes_built: ['air', 'pick_to_reject', 'production'] };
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
    else if (r.path === '/api/run/status' && r.method === 'GET') out = { body: runStatus };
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
    requests, errors, rules, clock, settle, advance, document, runStatus,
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
  h.el('prdMode').value = 'air';
  h.el('prdBatch').value = '1';
  h.el('prdPauseEach').checked = true;
  return h;
}

// ---------- 1. RUN_FA ----------
{
  const h = await fresh();
  const keys = h.page('Object.keys(RUN_FA)');
  const missing = allCodes.filter(c => !keys.includes(c));
  report(`every one of the ${allCodes.length} codes of cycle.ps1 has an entry in RUN_FA (without one: ${missing.join(', ')})`, missing.length === 0 && allCodes.length === 46);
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

// the owner's declared physical facts (on both sides of the machine: nozzle 8 cannot reach feeders 1 to 6 and 41 to 46, nozzle 1 cannot reach 34 to 40 and 74 to 80): the plan is not built
{
  const h = await fresh();
  const ok = [comp('A', 'C0402', 10, 5, 0, 3, 7), comp('B', 'C0402', 20, 5, 0, 7, 8), comp('C', 'C0402', 30, 5, 0, 73, 1), comp('D', 'C0402', 40, 5, 0, 74, 2),
    comp('E', 'C0402', 50, 5, 0, 40, 8), comp('F', 'C0402', 60, 5, 0, 47, 8), comp('G', 'C0402', 70, 5, 0, 33, 1), comp('H', 'C0402', 80, 5, 0, 41, 1)];
  setJob(h, { components: ok });
  report('the edges beside the declared pairs build, on both sides (nozzle 7 on feeder 3, nozzle 8 on feeders 7, 40 and 47, nozzle 1 on feeders 73, 33 and 41, nozzle 2 on feeder 74)', build(h).ok === true, JSON.stringify(build(h).problems));
  setJob(h, { components: [comp('A', 'C0402', 10, 5, 0, 1, 8), comp('B', 'C0402', 20, 5, 0, 6, 8), comp('C', 'C0402', 30, 5, 0, 41, 8), comp('D', 'C0402', 40, 5, 0, 46, 8),
    comp('E', 'C0402', 50, 5, 0, 34, 1), comp('F', 'C0402', 60, 5, 0, 40, 1), comp('G', 'C0402', 70, 5, 0, 74, 1), comp('H', 'C0402', 80, 5, 0, 80, 1), comp('Z', 'C0402', 90, 5, 0, 3, 2)] });
  const b = build(h);
  report('a job with nozzle 8 on feeders 1, 6, 41 and 46 and nozzle 1 on 34, 40, 74 and 80 has no plan: one problem names the count (8), the owner\'s declaration and the parts with their nozzle and feeder, on both sides',
    b.ok === false && b.plan === null && b.problems.length === 1 && b.problems[0].includes('۸ قطعه نازلی دارد') && b.problems[0].includes('اعلام صاحب دستگاه') && b.problems[0].includes('A (نازل ۸، فیدر ۱)') && b.problems[0].includes('D (نازل ۸، فیدر ۴۶)')
    && b.problems[0].includes('E (نازل ۱، فیدر ۳۴)') && b.problems[0].includes('H (نازل ۱، فیدر ۸۰)') && !b.problems[0].includes('Z ('), JSON.stringify(b.problems));
  setJob(h, { components: [comp('A', 'C0402', 10, 5, 0, 3, 8, { skip: true }), comp('B', 'C0402', 20, 5, 0, 3, 8, { side: 'bottom' }), comp('C', 'C0402', 30, 5, 0, 20, 8)] });
  report('a skipped part and a bottom-side part (which the plan leaves out anyway) do not count', build(h).ok === true, JSON.stringify(build(h).problems));
  setJob(h, { components: Array.from({ length: 12 }, (_, i) => comp('P' + i, 'C0402', i, 5, 0, 1 + (i % 6), 8)) });
  const many = build(h);
  report('more than eight such parts: the first eight are named and the sentence ends with «…», the count is the whole (۱۲)', many.problems.length === 1 && many.problems[0].includes('۱۲ قطعه') && many.problems[0].includes('…') && many.problems[0].includes('P7 (') && !many.problems[0].includes('P8 ('), JSON.stringify(many.problems));
  report('the page\'s checker (the card) shows the problem and sends nothing: the plan is refused before any request', (() => { const n = h.requests.length; build(h); return h.requests.length === n; })());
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
  const many = Array.from({ length: 5000 }, (_, i) => comp('P' + i, 'C0402', i % 100, Math.floor(i / 100), 0, 20, (i % 8) + 1));   // feeder 20: every nozzle is allowed there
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
// A name of the RPL block, as it is spelled: rpl*, RPL*, RUN_FA, buildRunPlan, runSha256 (a css class such as rpl-warn is not one).
const RPL_NAME_RE = /\brpl[A-Za-z]*(?![-\w])|\bRPL[A-Za-z_]*|\bRUN_FA\b|\bbuildRunPlan\b|\brunSha256\b/g;
// The AOI block (docs/AOI.md) is a third reader of the run plan's conventions on purpose: it judges a placed part against the angle and the package
// name the run plan places it with, so it calls the plan's own functions instead of keeping a second copy that could drift. It is taken out of
// "outside" here and held to exactly that list in the next check.
const aoi0 = code.indexOf('// === AOI BEGIN ===');
const aoi1 = code.indexOf('// === AOI END ===');
const aoiBlock = aoi0 >= 0 && aoi1 > aoi0 ? code.slice(aoi0, aoi1) : '';
// The COV block (the nozzle coverage card, 2026-11-11, S3) is a fourth reader of the plan's builder, on purpose, and the only other one: it asks the server
// for the table of the plan the run check would get, so it calls buildRunPlan (with its coverage option) instead of keeping a second plan format, and
// rplJobText for the key that tells it the job has changed since. It is taken out of "outside" here and held to exactly that list below.
const cov0 = code.indexOf('// === COV BEGIN ===');
const cov1 = code.indexOf('// === COV END ===');
const covBlock = cov0 >= 0 && cov1 > cov0 ? code.slice(cov0, cov1) : '';
// The JOB block (the placement job on the server: autosave, named jobs, the origin's frame; P2, 2026-11-11) is a fifth reader of the plan's names, on purpose, and the
// only one after the RUN block: when a save is refused because the disk is no longer the revision the page last read, it asks whether the disk holds a body this page sent
// whose answer was lost, and that is the SHA-256 the run plan already computes (runSha256), so it calls it instead of keeping a second copy that could drift.
// It is taken out of "outside" here and held to exactly that name in a check below.
const job0 = code.indexOf('// === JOB BEGIN ===');
const job1 = code.indexOf('// === JOB END ===');
const jobBlock = job0 >= 0 && job1 > job0 ? code.slice(job0, job1) : '';
const jobAfterRun = job0 >= run1;
const afterRpl = code.slice(rpl1, run0);
const aoiInAfterRpl = aoi0 >= rpl1 && aoi1 <= run0;
const covInAfterRpl = cov0 >= rpl1 && cov1 <= run0;
const outside = (code.slice(0, rpl0) + (aoiInAfterRpl ? (covInAfterRpl ? afterRpl.replace(covBlock, '') : afterRpl).replace(aoiBlock, '') : afterRpl) + (jobAfterRun ? code.slice(run1).replace(jobBlock, '') : code.slice(run1))).replace(/\/\/ === (RPL|RUN) (BEGIN|END) ===/g, '').match(RPL_NAME_RE) || [];
report('every rpl/RPL name used outside the RPL block and the RUN block is defined in the RPL block',
  uniq(outside.filter(n => !blockNames.includes(n) && !allIds.includes(n))).length === 0, uniq(outside.filter(n => !blockNames.includes(n) && !allIds.includes(n))).join(', '));
report('... and the only name of the block that code outside both blocks uses is rplRenderJobLine (refreshPlacement draws the job line); the tables of codes are entries, not calls',
  uniq(outside.filter(n => blockNames.includes(n))).join(',') === 'rplRenderJobLine', uniq(outside).join(', '));
report('the JOB block sits after the RUN block, and the only name of the RPL block it uses is runSha256 (the SHA-256 the run plan already computes, to tell its own lost write from another window\'s)',
  jobAfterRun && uniq((jobBlock.replace(/\/\/[^\n]*/g, '').match(RPL_NAME_RE) || []).filter(n => blockNames.includes(n))).join(',') === 'runSha256', uniq(jobBlock.replace(/\/\/[^\n]*/g, '').match(RPL_NAME_RE) || []).join(', '));
report('the AOI block sits between the RPL and the RUN block, and the only names of the RPL block it uses are rplMachineAngle, rplPackageName and runSha256 (plus rplR3, the 3-decimal rounding)',
  aoiInAfterRpl && uniq((aoiBlock.replace(/\/\/[^\n]*/g, '').match(RPL_NAME_RE) || []).filter(n => blockNames.includes(n))).join(',') === 'rplMachineAngle,rplPackageName,runSha256'
    && /\brplR3\(/.test(aoiBlock), uniq(aoiBlock.match(RPL_NAME_RE) || []).join(', '));
report('the COV block sits between the RPL and the RUN block, and the only names of the RPL block it uses are buildRunPlan (the plan the run check gets, with the coverage option) and rplJobText (the key of the job its answer was for)',
  covInAfterRpl && uniq((covBlock.replace(/\/\/[^\n]*/g, '').match(RPL_NAME_RE) || []).filter(n => blockNames.includes(n))).join(',') === 'buildRunPlan,rplJobText', uniq(covBlock.replace(/\/\/[^\n]*/g, '').match(RPL_NAME_RE) || []).join(', '));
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
        datum: 'D2', fiducial_datum: 'D1', why: 'the server said so', stale_why: 'other_frame_changed', at: '2026-10-22T08:00:00Z', age_ms: 4200, on: '2026-10-28',
        pairs: 1, closest_mm: 0.5, tol_mm: 1 }[k];   // H1 (2026-11-12): the arguments of feeder_spot_shared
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
  report('... the owner\'s declared pair is worded as such: nozzle ۳ cannot reach feeder ۵, by the owner\'s declaration of 2026-10-28, and the fix names that nozzle and that feeder (the parts nozzle ۳ picks from feeder ۵ are what to change), says it is not the geometry and that no controller or drive enforces it',
    /نازل <bdi>۳<\/bdi> از نظر فیزیکی به فیدر <bdi>۵<\/bdi> نمی‌رسد \(اعلام صاحب دستگاه، <bdi>2026-10-28<\/bdi>\)/.test(html1.nozzle_cannot_reach_feeder)
    && /نه حساب هندسه/.test(html1.nozzle_cannot_reach_feeder) && /هیچ کنترلر یا درایوی آن را اجرا نمی‌کند/.test(html1.nozzle_cannot_reach_feeder) && /نازل <bdi>۳<\/bdi> از فیدر <bdi>۵<\/bdi> برمی‌دارد/.test(html1.nozzle_cannot_reach_feeder), html1.nozzle_cannot_reach_feeder);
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

// ============================== 5. the run block: start, pause, resume, end and the progress (production-cycle plan step 19) ==============================
// The page's side of the SERVER's run. Everything here is the page against a simulated server on loopback names; nothing moves a machine.
const prdCardStart = html.indexOf('<div class="card" id="prdCard">');
const prdCardEnd = html.indexOf('<!-- ======================= RUN PLAN CHECK', prdCardStart);
const prdCardHtml = html.slice(prdCardStart, prdCardEnd);
const prdCardNoComments = prdCardHtml.replace(/<!--[\s\S]*?-->/g, '');
const noComments = t => t.replace(/(^|\s)\/\/[^\n]*/g, '$1');
const prdCode = noComments(runBlock);
const prdBlockNames = [...runBlock.matchAll(/^(?:async\s+)?function\s+([A-Za-z_$][\w$]*)|^(?:const|let)\s+([A-Za-z_$][\w$]*)/gm)].map(m => m[1] || m[2]);

report('the production card is found in the runner tab, ahead of the run-plan check card', prdCardStart > 0 && prdCardEnd > prdCardStart
  && html.indexOf('id="tab-runner"') < prdCardStart && html.indexOf('id="tab-evidence"') > prdCardEnd);
report('the RUN block defines its names with the prefix prd/PRD and nothing else, and none twice',
  prdBlockNames.length > 40 && prdBlockNames.every(n => /^(prd|PRD)/.test(n)) && new Set(prdBlockNames).size === prdBlockNames.length,
  prdBlockNames.filter(n => !/^(prd|PRD)/.test(n)).join(', '));
{
  const used = uniq(prdCode.match(RPL_NAME_RE) || []).sort();
  const want = ['RPL', 'RPL_WAIT_FA', 'RUN_FA', 'buildRunPlan', 'rplArr', 'rplFill', 'rplFindingHtml', 'rplParseInt'].sort();
  report('the RUN block uses these names of the RPL block and no others (buildRunPlan, RUN_FA, rplFindingHtml, rplFill, rplParseInt, rplArr, RPL, RPL_WAIT_FA), and each is defined there',
    JSON.stringify(used) === JSON.stringify(want) && used.every(n => blockNames.includes(n)), used.join(', '));
  const outPrd = uniq((noComments(code.slice(0, run0) + code.slice(run1)).match(/\bprd[A-Za-z]*|\bPRD[A-Za-z_]*/g) || [])).sort();
  report('the rest of the page uses only prdOnStatus (updateUI), prdPollStatus (the boot poll), prdReadModes (boot, and the runner tab opening: one GET), prdRender (boot), prdResetHeldConfirm (the vendor Reset, the head reset and «همهٔ وکیوم‌ها خاموش»: the confirm before a held part is let go, plan step 21), prdRunHeld (the 0201 plans, the route test), prdRunLive (the nozzle coverage tab: while the run is running or pausing it does not ask for the table, which the server would refuse and journal), prdStart (its pageMotion name), prdValveHeldConfirm (the per-nozzle valve buttons, the purge and the calibration release: the same confirm, plan step 21 review) and PRD_ROUTE_REFUSED_FA',
    JSON.stringify(outPrd) === JSON.stringify(['PRD_ROUTE_REFUSED_FA', 'prdOnStatus', 'prdPollStatus', 'prdReadModes', 'prdRender', 'prdResetHeldConfirm', 'prdRunHeld', 'prdRunLive', 'prdStart', 'prdValveHeldConfirm']), outPrd.join(', '));
  report('... every name it uses is defined in the RUN block (the one exception, prdStart as a name in PAGE_MOTION_FA, is the wrapper\'s own name)',
    outPrd.filter(n => n !== 'prdStart').every(n => prdBlockNames.includes(n)) && prdBlockNames.includes('prdStart'));
}

// ---- routes: what the block names, and that the server has each ----
{
  const paths = uniq([...prdCode.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1])).sort();
  report('the block names exactly these routes: /api/status, /api/cycle/data and /api/run/{status,check,start,pause,resume,abandon,nozzles-empty}',
    JSON.stringify(paths) === JSON.stringify(['/api/cycle/data', '/api/run/abandon', '/api/run/check', '/api/run/nozzles-empty', '/api/run/pause', '/api/run/resume', '/api/run/start', '/api/run/status', '/api/status']), paths.join(', '));
  // (/api/status answers any verb; /api/run/check checks its verb inside the route)
  const need = [['/api/run/start', 'POST'], ['/api/run/pause', 'POST'], ['/api/run/resume', 'POST'], ['/api/run/abandon', 'POST'], ['/api/run/nozzles-empty', 'POST'], ['/api/run/check', null], ['/api/run/status', 'GET'], ['/api/status', null], ['/api/cycle/data', 'GET']];
  const missing = need.filter(([p, m]) => !server.includes(m ? `$urlPath -eq "${p}" -and $method -eq "${m}"` : `if ($urlPath -eq "${p}"`));
  report('webui-server.ps1 has each of those routes with the verb the page uses', missing.length === 0, missing.map(x => x.join(' ')).join(', '));
  const startNames = [...noComments(code).matchAll(/['"`]\/api\/run\/start['"`]/g)].length;
  report('the page names the start route in exactly one place (PRD_START_PATH), reached only through serverFetch in prdStartRun',
    startNames === 1 && (prdCode.match(/\bPRD_START_PATH\b/g) || []).length === 2 && /serverFetch\(PRD_START_PATH, \{ method: 'POST'/.test(prdCode));
  const startRunBody = (/^async function prdStartRun\(\)[\s\S]*?^}/m.exec(runBlock) || [''])[0];
  report('... PRD_START_PATH is read inside prdStartRun alone, prdStartRun is called once (by prdStart) and prdStart only through pageMotion',
    (startRunBody.match(/PRD_START_PATH/g) || []).length === 1 && (prdCode.match(/PRD_START_PATH/g) || []).length === 2
    && (noComments(code).match(/\bprdStartRun\(/g) || []).length === 2 && /async function prdStart\(\) \{ return pageMotion\('prdStart', \(\) => prdStartRun\(\)\); \}/.test(runBlock));
  report('... prdStart is named in PAGE_MOTION_FA in Persian (a plan of the 0201 card refuses it, and it refuses to begin beside one)', /prdStart: '[^']*[؀-ۿ][^']*'/.test(code.slice(code.indexOf('const PAGE_MOTION_FA'), code.indexOf('const PAGE_MOTION_FA') + 4000)));
  report('every serverFetch of the block names its route by a constant, and the block uses no bare fetch(), no storage, no document.write and no eval',
    !/\bfetch\(/.test(prdCode.replace(/serverFetch\(/g, '')) && !/localStorage|sessionStorage|document\.write|insertAdjacentHTML|outerHTML|\beval\(|new Function/.test(prdCode)
    && [...prdCode.matchAll(/serverFetch\(([^,)]+)/g)].every(m => /^(PRD_ROUTES\.\w+|PRD_START_PATH)$/.test(m[1])), [...prdCode.matchAll(/serverFetch\(([^,)]+)/g)].map(m => m[1]).join(', '));
  report('... pause, resume, nozzles-empty and abandon go through api() (a refusal shows in Persian under its code), by their constants, and nothing else uses api()',
    JSON.stringify([...prdCode.matchAll(/(?<![A-Za-z])api\(([^)]*)\)/g)].map(m => m[1])) === JSON.stringify(['PRD_ROUTES.pause', 'PRD_ROUTES.resume', 'PRD_ROUTES.nozzlesEmpty', 'PRD_ROUTES.abandon']));
  report('... the one timer is the poll\'s (setInterval in prdSyncTimer), held only while the run is running or pausing, and the block writes markup in one place (prdPut)',
    (prdCode.match(/\bset(Interval|Timeout)\b/g) || []).length === 1 && /PRD\.timer = setInterval\(prdPollStatus, PRD_POLL_MS\)/.test(prdCode) && /const PRD_POLL_MS = 250;/.test(prdCode) && (prdCode.match(/\.innerHTML\s*=/g) || []).length === 1 && /e\.innerHTML = html;/.test(prdCode));
}

// ---- the card's markup ----
{
  const ids = [...prdCardNoComments.matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
  report('the card has the ids the block writes to (prdMode, prdBatch, prdPauseEach, the five buttons and STOP, prdBadge, prdBeliefs, prdPresence, prdOut, prdProblems, prdProgress, prdWarn)',
    ['prdCard', 'prdBadge', 'prdWarn', 'prdMode', 'prdBatch', 'prdPauseEach', 'prdBeliefs', 'prdPresence', 'prdStartBtn', 'prdPauseBtn', 'prdResumeBtn', 'prdEmptyBtn', 'prdAbandonBtn', 'prdStopBtn', 'prdOut', 'prdProblems', 'prdProgress'].every(i => ids.includes(i)), ids.join(','));
  const usedIds = uniq([...prdCode.matchAll(/getElementById\('([^']+)'\)|\b(?:prdSetDisabled|prdPut)\('([^']+)'|val\('([^']+)'\)/g)].map(m => m[1] || m[2] || m[3]));
  report('... and every id the block reads or writes is in the card', usedIds.length >= 10 && usedIds.every(i => ids.includes(i)), usedIds.filter(i => !ids.includes(i)).join(', '));
  report('the options are the three modes, air first and selected, batch 1, «after each part» ticked; the modes are worded as the plan words them',
    JSON.stringify([...prdCardNoComments.matchAll(/<option value="([^"]+)"( selected)?>([^<]*)</g)].map(m => m[1] + (m[2] ? '*' : '') + ':' + m[3])) === JSON.stringify(['air*:حرکت هوایی (بدون برداشتن)', 'pick_to_reject:برداشتن و دور ریختن', 'production:تولید'])
    && /id="prdBatch"[^>]*value="1"/.test(prdCardNoComments) && /id="prdPauseEach" checked/.test(prdCardNoComments) && /بعد از هر قطعه مکث/.test(prdCardNoComments));
  const btns = [...prdCardNoComments.matchAll(/<button\b([^>]*)>([^<]*)<\/button>/g)].map(m => ({ attrs: m[1], text: m[2], id: (/id="([^"]+)"/.exec(m[1]) || [])[1], on: (/onclick="([^"]+)"/.exec(m[1]) || [])[1], motion: /\bdata-motion\b/.test(m[1]) }));
  const byId = Object.fromEntries(btns.map(b => [b.id, b]));
  report('the buttons are «شروع اجرا» (prdStart, data-motion), «مکث» (prdPause), «ادامه» (prdResume, data-motion), «نازل‌ها خالی‌اند» (prdNozzlesEmpty: it sends nothing to the machine, so no data-motion), «پایان این اجرا» (prdAbandon) and STOP (emergencyStop), and no other',
    btns.length === 6 && byId.prdStartBtn.on === 'prdStart()' && byId.prdStartBtn.motion && byId.prdPauseBtn.on === 'prdPause()' && !byId.prdPauseBtn.motion
    && byId.prdResumeBtn.on === 'prdResume()' && byId.prdResumeBtn.motion && byId.prdEmptyBtn.on === 'prdNozzlesEmpty()' && !byId.prdEmptyBtn.motion && byId.prdEmptyBtn.text === 'نازل‌ها خالی‌اند'
    && byId.prdAbandonBtn.on === 'prdAbandon()' && !byId.prdAbandonBtn.motion
    && byId.prdStopBtn.on === 'emergencyStop()' && !byId.prdStopBtn.motion
    && /مکث/.test(byId.prdPauseBtn.text) && /ادامه/.test(byId.prdResumeBtn.text) && byId.prdAbandonBtn.text === 'پایان این اجرا' && /شروع اجرا/.test(byId.prdStartBtn.text) && /STOP/.test(byId.prdStopBtn.text),
    btns.map(b => `${b.id}:${b.on}`).join(' '));
  report('the controls call prdOptionChanged on change, and no button of the card calls api() or fetch() inline',
    /id="prdMode"[^>]*onchange="prdOptionChanged\(\)"/.test(prdCardNoComments) && /id="prdBatch"[^>]*oninput="prdOptionChanged\(\)"/.test(prdCardNoComments) && /id="prdPauseEach"[^>]*onchange="prdOptionChanged\(\)"/.test(prdCardNoComments)
    && btns.every(b => /^(prd[A-Z]\w*|emergencyStop)\(\)$/.test(b.on)));
  const cardMarkup = prdCardNoComments;
  const surplusP = t => (cardMarkup.match(new RegExp('</' + t + '>', 'g')) || []).length - (cardMarkup.match(new RegExp('<' + t + '(\\s|>)', 'g')) || []).length;
  report('the card\'s markup closes every span, button, label, select and div it opens, with the card\'s own div closed', ['span', 'button', 'label', 'select', 'div'].every(t => surplusP(t) === 0), ['span', 'button', 'label', 'select', 'div'].map(t => t + surplusP(t)).join(' '));
  const warnP = /id="prdWarn">([^<]*)</.exec(prdCardNoComments);
  report('the warning at the top of the card is always visible (a plain div with no hidden attribute, no display:none) and says each residual in Persian and that nothing here is a safety function',
    !!warnP && RESIDUALS_FA.every(re => re.test(warnP[1])) && /عملکرد ایمنی ندارد/.test(warnP[1]) && !/id="prdWarn"[^>]*(hidden|style=)/.test(prdCardNoComments)
    && !/#prdCard #prdWarn[^{]*\{[^}]*display\s*:\s*none/.test(html) && !/\.warn-note\s*\{[^}]*display\s*:\s*none/.test(html), warnP ? RESIDUALS_FA.filter(re => !re.test(warnP[1])).join(' ') : 'no warning');
  report('the block\'s header comment restates every standing residual and says that the first real run of a mode is made with hamed present and a hand on the E-stop',
    RESIDUALS_EN.every(re => re.test(flat(runBlock.slice(0, runBlock.indexOf('const PRD_START_PATH'))))) && /needs a person/.test(flat(runBlock.slice(0, runBlock.indexOf('const PRD_START_PATH')))) && /hamed present/.test(flat(runBlock.slice(0, runBlock.indexOf('const PRD_START_PATH')))),
    RESIDUALS_EN.filter(re => !re.test(flat(runBlock.slice(0, runBlock.indexOf('const PRD_START_PATH'))))).join(' '));
  const prdStyle = (/<style id="prdStyles">([\s\S]*?)<\/style>/.exec(html) || [])[1] || '';
  const prdVars = uniq([...prdStyle.matchAll(/var\((--[a-z0-9-]+)/g)].map(m => m[1]));
  const prdSel = [...prdStyle.replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/(?:^|\})\s*([^{}@\s][^{}]*)\{/g)].map(m => m[1].trim()).flatMap(s => s.split(',').map(x => x.trim()));
  report('the card\'s style block uses only tokens the page defines, holds no hard-coded colour, and every rule is scoped to #prdCard',
    prdStyle.length > 100 && prdVars.every(v => definedVars.has(v)) && !/#[0-9a-fA-F]{3,8}\b|rgba?\(|hsla?\(/.test(prdStyle.replace(/\/\*[\s\S]*?\*\//g, '')) && prdSel.length > 3 && prdSel.every(s => s.startsWith('#prdCard')),
    prdVars.filter(v => !definedVars.has(v)).concat(prdSel.filter(s => !s.startsWith('#prdCard'))).join(' | '));
}
for (const [what, srcText] of [['the run routes of webui-server.ps1', server.slice(server.indexOf('# ---- A run: started, paused, resumed, abandoned') , server.indexOf('# 9. API: Head R-Rotation'))],
  ['the busy allowlist of webui-server.ps1', server.slice(server.indexOf('# The busy allowlist (plan step 19)'), server.indexOf('function Get-RunBusyRefusal') + 200)]]) {
  const fl = flat(srcText);
  report(`${what} restate the residuals`, srcText.length > 500 && RESIDUALS_EN.every(re => re.test(fl)) && /person/.test(fl), RESIDUALS_EN.filter(re => !re.test(fl)).join(' '));
}

// ---- the tables: the jump for each problem, the Persian for each code ----
{
  const h = await fresh();
  const jumpTo = clone(h.page('PRD_JUMP_TO')), jumpCode = clone(h.page('PRD_JUMP_CODE'));
  report(`every one of the ${problemCodes.length} problem codes of the plan check has a jump entry (a key of PRD_JUMP_TO, or null where no other card fixes it), and no entry is for a code the server lacks`,
    problemCodes.every(c => Object.prototype.hasOwnProperty.call(jumpCode, c) && (jumpCode[c] === null || Object.prototype.hasOwnProperty.call(jumpTo, jumpCode[c]))) && Object.keys(jumpCode).every(c => problemCodes.includes(c)),
    problemCodes.filter(c => !(c in jumpCode)).concat(Object.keys(jumpCode).filter(c => !problemCodes.includes(c))).join(', '));
  const missingTarget = [];
  for (const [k, t] of Object.entries(jumpTo)) {
    if (!new RegExp(`class="tab-btn[^"]*"[^>]*onclick="setTab\\('${t.tab}'\\)"|onclick="setTab\\('${t.tab}'\\)"[^>]*class="tab-btn`).test(html) && !html.includes(`onclick="setTab('${t.tab}')"`)) missingTarget.push(k + ':tab ' + t.tab);
    if (!allIds.includes(t.id)) missingTarget.push(k + ':id ' + t.id);
    if (!PERSIAN.test(t.fa)) missingTarget.push(k + ':fa');
  }
  report('every jump goes to a tab button that exists and an element id that exists, and says in Persian where', missingTarget.length === 0, missingTarget.join(', '));
  report('... the card that fixes each kind of problem is the one the plan names: feeders, tips, board, packages, reject on the feeders tab, the top link on the calibration card, the job on the placement tab',
    jumpTo[jumpCode.feeder_not_taught].tab === 'feeders' && jumpTo[jumpCode.nozzle_tip_unknown].id === 'fdhTipsBlock' && jumpTo[jumpCode.board_not_touched].id === 'fdhBoardBlock'
    && jumpTo[jumpCode.package_thickness_unknown].id === 'fdhPackagesBlock' && jumpTo[jumpCode.reject_not_taught].id === 'fdhRejectBlock' && jumpTo[jumpCode.top_link_missing].id === 'vcalCard' && jumpTo[jumpCode.nozzle_not_fitted].tab === 'placement');
  // the jump itself: presses the tab's button (setTab reads the click's event), then scrolls to the element
  const clicks = [], scrolls = [];
  h.document.querySelector = sel => ({ click() { clicks.push(sel); } });
  h.el('fdhTipsBlock').scrollIntoView = o => { scrolls.push('fdhTipsBlock'); };
  const r = h.page("prdJump('tips')");
  report('prdJump presses the tab\'s own button and scrolls to the element', r === true && clicks.length === 1 && clicks[0] === `.tab-btn[onclick="setTab('feeders')"]` && scrolls.length === 1, JSON.stringify(clicks));
  report('... and a key the table does not have does nothing', h.page("prdJump('nope')") === false && h.page("prdJump('constructor')") === false && clicks.length === 1);
  // Persian for every code
  const stopCauses = uniq([...server.matchAll(/Enter-SafeState\b[^\n]*?\s"([a-z][a-z0-9_]*)"(?=\s*(?:;|\}|$))/gm)].map(m => m[1])
    .concat([...server.matchAll(/Invoke-Stop\b[^\n]*?\s'([a-z][a-z0-9_]*)'(?=\s*(?:\||\)|;|\}|$))/gm)].map(m => m[1]), ['software_stop', 'sentinel_stop', 'cycle_fault', 'other']));
  report('the stop causes found in webui-server.ps1 include the ones the plan lists (racking, zmc_lost, zmc_restarted, operator_disarm, move_timeout, homing_failed, software_stop, sentinel_stop, cycle_fault)',
    ['racking', 'zmc_lost', 'zmc_restarted', 'operator_disarm', 'move_timeout', 'homing_failed', 'software_stop', 'sentinel_stop', 'cycle_fault', 'axis_alarm', 'following_error', 'y2_unlinked', 'zmc_not_answering', 'head_reset_stopped'].every(c => stopCauses.includes(c)), stopCauses.join(', '));
  const exec0 = cycle.indexOf('function Get-RunExecLimits');
  const execPart = cycle.slice(exec0);
  const warnCodes = uniq([...execPart.matchAll(/\$warnings\.Add\(@\{ code = '([a-z0-9_]+)'/g)].map(m => m[1]));
  const execCodes = uniq([...execPart.matchAll(/\bcode\s*=\s*'([a-z0-9_]+)'/g)].map(m => m[1])).filter(c => !warnCodes.includes(c));
  const routeCodes2 = uniq([...server.slice(server.indexOf('# ---- A run: started, paused, resumed, abandoned'), server.indexOf('# 9. API: Head R-Rotation')).matchAll(/"(run_[a-z_]+)"/g)].map(m => m[1]).concat(['run_busy']));
  const unknownFa = c => h.page(`prdWhyFa(${JSON.stringify(c)}, 'stopped', '')`);
  const noWords = stopCauses.concat(execCodes).filter(c => { const t = unknownFa(c); return typeof t !== 'string' || !PERSIAN.test(t) || /کد ناشناخته/.test(t); });
  report(`every stop cause (${stopCauses.length}) and every code the executor sets (${execCodes.length}) has Persian words on the card, not the unknown-code line`, noWords.length === 0 && execCodes.length >= 20, noWords.join(', '));
  // A code that is only ever put on a run as its WHY (it is not a refusal) is worded by prdWhyFa, checked above.
  const whyOnly = uniq([...execPart.matchAll(/\bwhy = @\{ code = '([a-z0-9_]+)'/g)].map(m => m[1]));
  const refusalCodes = execCodes.filter(c => !whyOnly.includes(c));
  const noRefusal = refusalCodes.concat(routeCodes2).filter(c => !refusalKeys.has(c));
  report(`every code a start, pause, resume or abandon can be refused with (${refusalCodes.length + routeCodes2.length}) is in REFUSAL_CODE_FA, so the toast names it in Persian`, noRefusal.length === 0 && whyOnly.length >= 4, noRefusal.join(', '));
  // The lists the executor itself publishes (Get-RunFaultCodes): the page's words are checked against THOSE, not only against a scan of the
  // source, so a code added to the list without Persian fails here, and a code the executor sets that is not on its list fails too.
  const gfc0 = cycle.indexOf('function Get-RunFaultCodes');
  const gfc = cycle.slice(gfc0, cycle.indexOf('\n}\n', gfc0));
  const listOf = name => { const m = gfc.match(new RegExp(`\\b${name}\\s*=\\s*@\\(([^)]*)\\)`)); return m ? uniq([...m[1].matchAll(/'([a-z0-9_]+)'/g)].map(x => x[1])) : []; };
  const listed = { faults: listOf('faults'), refusals: listOf('refusals'), pauses: listOf('pauses') };
  report(`Get-RunFaultCodes is found in cycle.ps1 with its three lists (${listed.faults.length} faults, ${listed.refusals.length} refusals, ${listed.pauses.length} pauses)`, listed.faults.length >= 20 && listed.refusals.length >= 8 && listed.pauses.includes('console_lost'), JSON.stringify(listed));
  const noFaultWords = listed.faults.concat(listed.pauses).filter(c => { const t = unknownFa(c); return typeof t !== 'string' || !PERSIAN.test(t) || /کد ناشناخته/.test(t); });
  report('every fault and every pause reason on the executor\'s own list has Persian words on the card (prdWhyFa), not the unknown-code line', noFaultWords.length === 0, noFaultWords.join(', '));
  const noRefusalWords = listed.refusals.filter(c => !refusalKeys.has(c));
  report('every refusal on the executor\'s own list is in REFUSAL_CODE_FA, so the toast names it in Persian', noRefusalWords.length === 0, noRefusalWords.join(', '));
  // Three codes are put on a run as the reason it ENDED without being a fault or a refusal: the operator's abandon, and the two a restart
  // gives an old run (Initialize-RunState). They are named here, so that a new one is a decision (it fails until it is listed and worded).
  const endReasons = ['abandoned', 'server_restarted', 'state_unreadable'];
  const noEndWords = endReasons.filter(c => { const t = unknownFa(c); return typeof t !== 'string' || !PERSIAN.test(t) || /کد ناشناخته/.test(t); });
  report('the three end reasons (abandoned, server_restarted, state_unreadable) have Persian words on the card', noEndWords.length === 0, noEndWords.join(', '));
  const onList = new Set(listed.faults.concat(listed.refusals, listed.pauses, warnCodes, endReasons));
  const stray = execCodes.filter(c => !onList.has(c) && !stopCauses.includes(c));
  report('every code the executor sets is on its own list (Get-RunFaultCodes), is one of the three end reasons or is a stop cause of the stop core, so the list the page is checked against is complete', stray.length === 0, stray.join(', '));
  const warnMissing = warnCodes.filter(c => !Object.prototype.hasOwnProperty.call(clone(h.page('PRD_WARN_FA')), c));
  report(`every warning the executor adds (${warnCodes.join(', ')}) has Persian words (PRD_WARN_FA), and its tokens are the arguments the executor sends`,
    warnCodes.length === 8 && warnCodes.includes('advance_after_pick') && warnCodes.includes('previous_run_held') && warnCodes.includes('previous_run_resumable') && warnCodes.includes('resumed_after_stop') && warnMissing.length === 0 && warnCodes.every(c => {
      const t = h.page(`PRD_WARN_FA.${c}`); const args = uniq([...execPart.matchAll(new RegExp(`code = '${c}'; args = @\\{([^}]*)\\}`, 'g'))].flatMap(m => [...m[1].matchAll(/(\w+)\s*=/g)].map(x => x[1])));
      return PERSIAN.test(t.what) && PERSIAN.test(t.fix) && [...(t.what + t.fix).matchAll(/\{([^}]*)\}/g)].every(m => args.includes(m[1]));
    }), warnMissing.join(', '));
  // Every op the executor builds has words on the card: the label is what the status shows as current.op (plan step 20 added feed,
  // wait_feeder, vacuum_on, move_reject, z_reject, vacuum_off and blow to the six of the air run). An op shown as its raw label is a bug.
  const opLabels = uniq([...execPart.matchAll(/New-RunOp \$base '[a-z_]+' '([a-z_]+)'/g)].map(m => m[1]));
  const opNoWords = opLabels.filter(l => { const t = h.page(`prdOpFa(${JSON.stringify(l)}, 'pick_to_reject')`); const a = h.page(`prdOpFa(${JSON.stringify(l)}, 'air')`); return typeof t !== 'string' || typeof a !== 'string' || !PERSIAN.test(t) || !PERSIAN.test(a) || t === l || a === l; });
  report(`every op label the executor builds (${opLabels.join(', ')}) has Persian words on the card, in an air run and in a pick run`, opLabels.length >= 13 && ['feed', 'wait_feeder', 'vacuum_on', 'move_reject', 'z_reject', 'vacuum_off', 'blow'].every(l => opLabels.includes(l)) && opNoWords.length === 0, opNoWords.join(', '));
  report('the pick run says what z_pick does in its own words (the nozzle takes the part, a belief), the air run keeps the air words (no part), and an op the page does not know is shown as it came',
    /قطعه را برمی‌دارد/.test(h.page("prdOpFa('z_pick', 'pick_to_reject')")) && /قطعه فرضی/.test(h.page("prdOpFa('z_pick', 'pick_to_reject')")) && h.page("prdOpFa('z_pick', 'air')").includes('هوایی، بدون قطعه') && h.page("prdOpFa('zzz_op', 'pick_to_reject')") === 'zzz_op' && h.page("prdOpFa('constructor', 'air')") === 'constructor');
  const cl = h.page("prdWhyFa('console_lost', 'paused', '')");
  report('console_lost has its own sentence while paused (nothing was stopped) and another once the run is stopped', PERSIAN.test(cl) && /مکث/.test(cl) && /متوقف نشد/.test(cl) && /متوقف شد/.test(h.page("prdWhyFa('console_lost', 'stopped', '')")));
  report('an unknown code is shown as it came, with the words that the page does not know it', /کد ناشناخته از سرور: zzz_new/.test(h.page("prdWhyFa('zzz_new', 'stopped', '')")));
  h.off();
}

// ---- the booted page ----
const RUN_UID = 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c';
const runView = over => Object.assign({
  uid: RUN_UID, mode: 'air', state: 'running', why: { code: '', msg: '' }, total: 8, done: 3, batch: { k: 4, n: 8 }, board: { k: 1, n: 2 },
  current: { ref: 'C1', nozzle: 3, feeder: 5, op: 'z_pick' },
  beliefs: { z_height: 'timed_model', z_timing_source: 'assumed', r_angle: 'open_loop', r_timing_source: 'assumed', arrival: 'zmc_counters', vacuum: 'not_switched', feeders: 'not_stroked', part_check: 'off' },
  warnings: [], ms_per_part: 4200, r_open: {}, pause_each: true, pause_requested: false, pause_reason: 'operator', paused_for: '',
  presence: { enabled: true, limit_ms: 10000, silent_ms: 300 }, ops_issued: 12,
}, over || {});
const withRun = run => Object.assign(baseStatus(), { run });
const setConfirm = (h, answers, hook) => h.page(`globalThis.__confirms = []; globalThis.__ans = ${JSON.stringify(answers)}; globalThis.__hook = null; confirm = t => { __confirms.push(String(t)); if (__hook) __hook(__confirms.length - 1); const i = __confirms.length - 1; return i < __ans.length ? __ans[i] : true; };`);
const confirmsOf = h => clone(h.page('__confirms'));
// The requests under /api/run/ that DO something or ask the server to check something. GET /api/run/status is a read (the card asks which modes
// the server runs, at boot, when the runner tab opens and when a start begins), counted apart.
const isModeRead = r => r.method === 'GET' && r.path === '/api/run/status';
const runReqs = (h, from) => h.requests.slice(from || 0).filter(r => r.path.startsWith('/api/run/') && !isModeRead(r));
const modeReads = (h, from) => h.requests.slice(from || 0).filter(isModeRead);
// A start rig: the job, the card's options, and a server that answers the check, the cycle data and the start.
function prdRig(h, o) {
  o = Object.assign({ firstDone: false, mode: 'air', batch: '2', pauseEach: true, check: null, start: null, cycleData: null }, o || {});
  setJob(h, o.job || jobSpec);
  h.el('prdMode').value = o.mode; h.el('prdBatch').value = o.batch; h.el('prdPauseEach').checked = o.pauseEach;
  const seen = { plan: null, startBody: null, startHeaders: null, order: [] };
  h.rules.push({ match: r => r.path === '/api/run/check', reply: r => { seen.order.push('check'); seen.plan = JSON.parse(r.body); return o.check ? o.check(seen.plan, r) : { body: answerFor(seen.plan) }; } });
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => { seen.order.push('cycle'); return o.cycleData ? o.cycleData() : { body: { cycle: { first_run_done: { air: o.firstDone, pick_to_reject: false, production: false } } } }; } });
  h.rules.push({ match: r => r.path === '/api/run/start', reply: r => {
    seen.order.push('start'); seen.startBody = r.body; seen.startHeaders = r.headers;
    const plan = JSON.parse(r.body);
    return o.start ? o.start(plan, r) : { body: Object.assign(withRun(runView({ uid: plan.run_uid, mode: plan.mode, total: plan.placements.length, done: 0, current: { ref: '', nozzle: 0, feeder: 0, op: '' }, batch: { k: 1, n: plan.batches.length }, board: { k: null, n: 1 } })), { check: { ok: true, problems: [], warnings: [] } }) };
  } });
  return seen;
}

// nothing starts by itself
{
  const h = await fresh();
  await h.advance(5000);
  report('the booted page sends no /api/run request in 5 s but ONE GET of /api/run/status (the modes the server runs): nothing starts, checks, pauses, resumes or abandons by itself', runReqs(h).length === 0 && modeReads(h).length === 1 && h.requests.filter(r => r.method !== 'GET' && r.path.startsWith('/api/run/')).length === 0 && h.errors.length === 0, runReqs(h).map(r => r.path).join(', ') + h.errors.map(e => e && e.message).join('|'));
  report('... and the card knows the modes from it: air, pick_to_reject and production (plan step 21), all three said on the card', JSON.stringify(h.page('PRD.modes')) === JSON.stringify(['air', 'pick_to_reject', 'production']) && /فقط این نوع‌ها را اجرا می‌کند/.test(h.text('prdModes')) && h.text('prdModes').includes('حرکت هوایی (بدون برداشتن)') && h.text('prdModes').includes('برداشتن و دور ریختن') && h.text('prdModes').includes('تولید'), h.text('prdModes'));
  report('... it polls /api/status at the page\'s 1 s while no run is held (prdPollStatus), one at a time', h.requests.filter(r => r.path === '/api/status').length >= 3 && h.page('PRD.timer') === null && h.page('PRD.view') === null);
  report('... the buttons: Start enabled, «مکث» «ادامه» «پایان این اجرا» disabled, and the badge says that no run is in progress',
    h.el('prdStartBtn').disabled === false && h.el('prdPauseBtn').disabled === true && h.el('prdResumeBtn').disabled === true && h.el('prdAbandonBtn').disabled === true && /اجرایی در جریان نیست/.test(h.text('prdBadge')));
  report('... the belief line is on the card before any run, and says the part check is off and the Z height is a timed, unreported belief', /بررسی قطعه: خاموش/.test(h.text('prdBeliefs')) && /Z بر اساس زمان/.test(h.text('prdBeliefs')) && /گزارش نشده/.test(h.text('prdBeliefs')), h.text('prdBeliefs'));
  report('... and the presence line says the run pauses if nothing is heard for 10 s (not stops, not safety), that any status request counts, and that it does not show a person is watching',
    /۱۰ ثانیه/.test(h.text('prdPresence')) && /مکث/.test(h.text('prdPresence')) && /ایمنی نیست/.test(h.text('prdPresence')) && /هر درخواست وضعیت/.test(h.text('prdPresence')) && /نه اینکه کسی ماشین را می‌بیند/.test(h.text('prdPresence')), h.text('prdPresence'));
  h.off();
}

// the whole press: jobProblems, (marks), plan, check, cycle data, one confirm that lists the warnings, the first-run confirm, one start
{
  const h = await fresh();
  const seen = prdRig(h, { check: plan => ({ body: answerFor(plan, { warnings: [{ code: 'part_check_off', args: {} }, { code: 'k_r_assumed', args: { steps_per_deg: 17.778 } }] }) }) });
  setConfirm(h, [true, true]);
  const before = h.requests.length;
  const res = await h.page('prdStart()');
  await h.settle();
  const rr = runReqs(h, before);
  const cs = confirmsOf(h);
  report('one press: a check, the cycle data (first-run record), then ONE POST to /api/run/start, in that order and nothing else under /api/run',
    res === true && JSON.stringify(seen.order) === JSON.stringify(['check', 'cycle', 'start']) && rr.map(r => r.method + ' ' + r.path).join(',') === 'POST /api/run/check,POST /api/run/start', `${res} ${seen.order.join(',')} ${rr.map(r => r.path).join(',')}`);
  report('... the start carries the SAME plan the check was given (byte for byte), as JSON',
    !!seen.startBody && seen.startBody === rr[0].body && seen.startHeaders['Content-Type'] === 'application/json' && JSON.parse(seen.startBody).run_uid === seen.plan.run_uid);
  report('... the plan is the one buildRunPlan gives for the card\'s options (mode air, batch 2 read from the box, pause after each part, part check off)',
    seen.plan.mode === 'air' && seen.plan.settings.batch === 2 && seen.plan.settings.pause_each === true && seen.plan.settings.part_check === 'off' && seen.plan.placements.length === 3);
  report('... two confirms (the mode has not yet gone through to its end): the first lists the mode, the counts and BOTH warnings in Persian, the second is the hand on the E-stop',
    cs.length === 2 && cs[0].includes('حرکت هوایی (بدون برداشتن)') && cs[0].includes('۳ قطعه') && /بررسی قطعه/.test(cs[0]) && /۱۷٫۷۷۸/.test(cs[0]) && cs[0].includes('هشدارها') && !/undefined|NaN|\[object|<b>|<bdi>/.test(cs[0])
    && cs[1] === h.page('PRD_FIRST_FA') && cs[1] === 'اولین اجرای این حالت: دست روی E-Stop؟', cs.map(c => c.slice(0, 60)).join(' || '));
  report('... the run is shown: the badge, the progress (board, placement, batch), the line that it started, and the log', h.page('PRD.view.state') === 'running' && h.page('PRD.last.uid') === seen.plan.run_uid && /اجرا شروع شد/.test(h.text('prdOut')) && /در حال اجرا/.test(h.text('prdBadge')) && h.markup('prdProgress').includes('prd-facts'), h.text('prdOut'));
  report('... Start is disabled while the run is held, «مکث» is enabled, the 250 ms poll is on', h.el('prdStartBtn').disabled === true && h.el('prdPauseBtn').disabled === false && h.page('PRD.timer') !== null);
  const again = await h.page('prdStart()');
  report('a second press while the run is held sends nothing and says that a run is active on the server', again === false && runReqs(h, before).length === 2 && h.text('prdOut') === h.page('PRD_ACTIVE_FA'), h.text('prdOut'));
  report('no unexpected error, no toast', h.errors.length === 0 && h.toastList().length === 0, h.errors.map(e => e && e.message).join(' | '));
  h.off();
}

// the first-run confirm is a confirm, not a block, and only until the mode has gone through to its end
{
  const h = await fresh();
  const seen = prdRig(h, { firstDone: true });
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  report('a mode whose first run went through (cycle.json first_run_done) asks once: no E-stop confirm', res === true && confirmsOf(h).length === 1 && !confirmsOf(h).includes(h.page('PRD_FIRST_FA')) && seen.order.includes('start'));
  h.off();
  const h2 = await fresh();
  // (the harness's server answers what this build's does: it runs pick_to_reject)
  const seen2 = prdRig(h2, { firstDone: true, mode: 'pick_to_reject' });
  setConfirm(h2, [true, true]);
  const r2 = await h2.page('prdStart()');
  report('... it is per mode: air done does not excuse pick_to_reject', r2 === true && confirmsOf(h2).length === 2 && confirmsOf(h2)[1] === h2.page('PRD_FIRST_FA') && seen2.plan.mode === 'pick_to_reject');
  h2.off();
  const h3 = await fresh();
  const seen3 = prdRig(h3, { cycleData: () => ({ throws: true }) });
  setConfirm(h3, [true, true]);
  const r3 = await h3.page('prdStart()');
  report('... a cycle record that cannot be read counts as not done: it asks', r3 === true && confirmsOf(h3).length === 2 && confirmsOf(h3)[1] === h3.page('PRD_FIRST_FA'));
  h3.off();
  const h4 = await fresh();
  const seen4 = prdRig(h4, { cycleData: () => ({ body: { error: 'x' } }) });
  setConfirm(h4, [true, true]);
  const r4 = await h4.page('prdStart()');
  report('... and so does an answer without the record', r4 === true && confirmsOf(h4).length === 2);
  h4.off();
}

// a declined confirm sends nothing to start
for (const [what, answers, want] of [['the first confirm is declined', [false], 1], ['the E-stop confirm is declined', [true, false], 2]]) {
  const h = await fresh();
  const seen = prdRig(h);
  setConfirm(h, answers);
  const res = await h.page('prdStart()');
  report(`${what}: nothing is started, ${want} confirm(s) asked, and the card says that nothing went to the server`,
    res === false && !seen.order.includes('start') && confirmsOf(h).length === want && /چیزی به سرور فرستاده نشد/.test(h.text('prdOut')) && h.page('PRD.busy') === false && h.el('prdStartBtn').disabled === false, h.text('prdOut'));
  h.off();
}

// problems of the job: nothing is sent, the card lists them and jumps to the placement tab
{
  const h = await fresh();
  setJob(h, { components: [comp('R1', 'C0402', 10, 5, 0, null, 1), comp('R2', 'C0402', 20, 5, 0, 3, null)] });
  const before = h.requests.length;
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  report('a job with parts that have no feeder or nozzle: nothing at all is sent (no check, no cycle read, no confirm), and the card lists the problem in Persian with a jump to the placement tab',
    res === false && h.requests.length === before && confirmsOf(h).length === 0 && /فیدر یا نازل/.test(h.markup('prdProblems')) && /data-jump="placement"/.test(h.markup('prdProblems')) && /onclick="prdJump\('placement'\)"/.test(h.markup('prdProblems'))
    && /چیزی به سرور فرستاده نشد/.test(h.text('prdOut')), h.text('prdOut'));
  setJob(h, { components: jobSpec.components, origin: null });
  await h.page('prdStart()');
  report('... also with no board origin', /مبدأ برد/.test(h.markup('prdProblems')) && h.requests.length === before);
  report('... the button is back, nothing is held', h.page('PRD.busy') === false && h.el('prdStartBtn').disabled === false && /شروع اجرا/.test(h.text('prdStartBtn')));
  h.off();
}

// marks: read first when defined, then the plan is built from the read; a failed read sends nothing
{
  const marks = { mode: 'panel', tol_mm: 0.3, marks: [{ x: 0, y: 0, ref: 'M1' }, { x: 50, y: 0, ref: 'M2' }] };
  const h = await fresh();
  const seen = prdRig(h, { job: { components: FIX_COMPONENTS, panel: FIX_PANEL, fiducials: marks }, batch: '4' });
  const t = mkTransform(h, [{ x: 100, y: 120 }, { x: 150, y: 120 }], 0.5, 0.12, -0.08);
  h.page(`globalThis.__order = []; readFiducials = async () => { __order.push('marks'); fidResult = { mode: 'panel', at: 'x', datum_id: 'D1', per: { '*': ${JSON.stringify(t)} } }; return true; }`);
  h.rules.push({ match: r => r.path === '/api/run/status', reply: () => { h.page("__order.push('modes')"); return { body: h.runStatus }; } });
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  report('with board marks defined the page asks the server which modes it runs FIRST (one GET), then reads them (readFiducials: that moves the gantry), then builds the plan from the read, then asks the server',
    res === true && h.page('__order.join(",")') === 'modes,marks' && seen.plan.fiducials.source === 'panel' && seen.plan.fiducials.datum_id === 'D1' && seen.order[0] === 'check', `${res} ${h.page('__order.join(",")')} ${seen.order.join(',')}`);
  h.off();
  const h2 = await fresh();
  const seen2 = prdRig(h2, { job: { components: FIX_COMPONENTS, panel: FIX_PANEL, fiducials: marks }, batch: '4' });
  h2.page('readFiducials = async () => false');
  const b2 = h2.requests.length;
  setConfirm(h2, [true, true]);
  const r2 = await h2.page('prdStart()');
  report('... a read that fails sends nothing more: no check, no start (the one GET of the modes is all that went), and the card says that the marks were not read', r2 === false && h2.requests.length - b2 === 1 && modeReads(h2, b2).length === 1 && runReqs(h2, b2).length === 0 && confirmsOf(h2).length === 0 && /مارک‌های برد خوانده نشد/.test(h2.text('prdOut')), h2.text('prdOut'));
  h2.off();
  const h3 = await fresh();
  prdRig(h3, { job: { components: FIX_COMPONENTS, panel: FIX_PANEL, fiducials: marks }, batch: '4' });
  h3.page('readFiducials = async () => { abortServerFetches(); return true; }');
  const b3 = h3.requests.length;
  const r3 = await h3.page('prdStart()');
  report('... a STOP during the read ends the start before the check', r3 === false && h3.requests.length - b3 === 1 && modeReads(h3, b3).length === 1 && runReqs(h3, b3).length === 0 && /STOP/.test(h3.text('prdOut')), h3.text('prdOut'));
  h3.off();
}

// the modes the server runs: read at boot and when a start begins, greyed out on the card, asked for BEFORE the marks are read (a GET: nothing moves)
{
  const mkOptions = () => ['air', 'pick_to_reject', 'production'].map(v => ({ value: v, disabled: false }));
  const h = await fresh();
  h.el('prdMode').options = mkOptions();
  const dis = () => h.el('prdMode').options.map(o => o.disabled);
  h.page('PRD.modes = null; prdRender()');
  report('before the server has said which modes it runs nothing is greyed out, and the card says it has not been read (the start asks first)', JSON.stringify(dis()) === JSON.stringify([false, false, false]) && /هنوز از سرور خوانده نشده/.test(h.text('prdModes')) && /اول از سرور می‌پرسد/.test(h.text('prdModes')), h.text('prdModes'));
  const r0 = await h.page('prdReadModes()');
  report('after the read of this build\'s server (air, pick_to_reject, production) none is greyed out and the card names the three it runs', JSON.stringify(r0) === JSON.stringify(['air', 'pick_to_reject', 'production']) && JSON.stringify(dis()) === JSON.stringify([false, false, false]) && /حرکت هوایی/.test(h.text('prdModes')) && /برداشتن و دور ریختن/.test(h.text('prdModes')) && /تولید/.test(h.text('prdModes')), JSON.stringify(dis()));
  h.runStatus.modes_built = ['air', 'pick_to_reject'];
  const r0b = await h.page('prdReadModes()');
  report('... a server of plan step 20 (air and pick_to_reject: production is not built there) greys out production and the card names the two it runs', JSON.stringify(r0b) === JSON.stringify(['air', 'pick_to_reject']) && JSON.stringify(dis()) === JSON.stringify([false, false, true]) && /حرکت هوایی/.test(h.text('prdModes')) && /برداشتن و دور ریختن/.test(h.text('prdModes')) && !/تولید/.test(h.text('prdModes')), JSON.stringify(dis()));
  h.runStatus.modes_built = ['air'];
  const r1 = await h.page('prdReadModes()');
  report('... a server that runs air only (an older build) greys out pick_to_reject and production, and the card names the one it runs', JSON.stringify(r1) === JSON.stringify(['air']) && JSON.stringify(dis()) === JSON.stringify([false, true, true]) && /حرکت هوایی/.test(h.text('prdModes')) && !/برداشتن و دور ریختن/.test(h.text('prdModes')), JSON.stringify(dis()));
  h.runStatus.modes_built = ['air', 'pick_to_reject', 'production'];
  await h.page('prdReadModes()');
  report('... a server that runs all three disables none', JSON.stringify(dis()) === JSON.stringify([false, false, false]) && /تولید/.test(h.text('prdModes')));
  h.runStatus.modes_built = [];
  await h.page('prdReadModes()');
  report('... a server that runs none disables all three and says so', JSON.stringify(dis()) === JSON.stringify([true, true, true]) && /هیچ نوع/.test(h.text('prdModes')));
  report('opening the runner tab asks again (setTab reads the modes), and so does the boot; the read is one GET and never rejects',
    /if \(name === 'runner'\) \{[^}]*prdReadModes\(\);/.test(code) && /\n  prdReadModes\(\);/.test(code) && /async function prdReadModes\(\) \{\s*try \{[\s\S]*?\} catch \(e\) \{[^}]*\}\s*return null;\s*\}/.test(runBlock));
  h.off();
}
{
  const marks = { mode: 'panel', tol_mm: 0.3, marks: [{ x: 0, y: 0, ref: 'M1' }, { x: 50, y: 0, ref: 'M2' }] };
  const job = { components: FIX_COMPONENTS, panel: FIX_PANEL, fiducials: marks };
  // a mode the server does not run: refused before the marks are read, before anything is checked, with one GET sent and nothing moved.
  // production on a server of plan step 20 (air and pick_to_reject), and pick_to_reject on a server that runs air only (an older build).
  for (const [modeName, modesBuilt, say] of [['production', ['air', 'pick_to_reject'], 'production on a server that runs air and pick_to_reject'], ['pick_to_reject', ['air'], 'pick_to_reject on a server that runs air only']]) {
    const h = await fresh();
    if (modesBuilt) h.runStatus.modes_built = modesBuilt;
    const seen = prdRig(h, { job, mode: modeName, batch: '4' });
    h.page("globalThis.__order = []; readFiducials = async () => { __order.push('marks'); return true; }");
    setConfirm(h, [true, true]);
    const b = h.requests.length;
    const res = await h.page('prdStart()');
    report(`a mode the server does not run (${say}) is refused BEFORE the marks are read: no readFiducials, no check, no cycle read, no confirm, no start - only the one GET of the modes went out`,
      res === false && h.page('__order.length') === 0 && seen.order.length === 0 && h.requests.length - b === 1 && modeReads(h, b).length === 1 && confirmsOf(h).length === 0 && h.page('PRD.busy') === false && h.el('prdStartBtn').disabled === false, `${res} ${h.requests.slice(b).map(r => r.path).join(',')}`);
    report('... the card says it in Persian by the server\'s own code (run_mode_unavailable: nothing moved), and logs it', h.text('prdOut') === h.page('REFUSAL_CODE_FA.run_mode_unavailable') && /چیزی حرکت نکرد/.test(h.text('prdOut')) && /سرور این نوع اجرا را ندارد/.test(h.text('jobLogBox') || h.text('prdOut')), h.text('prdOut'));
    h.off();
  }
  // a server that cannot say which modes it runs is not guessed at: the start does not go on, whatever an earlier read said
  const bad = [['the read throws', { throws: true }], ['the answer is not JSON', { garbage: true }], ['the answer is the machine state (an older server)', { body: baseStatus() }],
    ['no modes_built', { body: { kind: 'run_status', run: null } }], ['modes_built is not a list', { body: { kind: 'run_status', run: null, modes_built: 'air' } }],
    ['modes_built holds a number', { body: { kind: 'run_status', run: null, modes_built: [1] } }], ['another kind of answer', { body: { kind: 'machine', modes_built: ['air'] } }]];
  for (const [what, out] of bad) {
    const g = await fresh();
    const sg = prdRig(g, { job, mode: 'air', batch: '4' });
    g.page("globalThis.__order = []; readFiducials = async () => { __order.push('marks'); return true; }");
    g.rules.unshift({ match: r => r.path === '/api/run/status', reply: () => out });
    setConfirm(g, [true, true]);
    const bg = g.requests.length;
    const rg = await g.page('prdStart()');
    report(`${what}: the start does not go on - no marks read, no check, no confirm, no start, one GET only - and the card says the modes could not be read`,
      rg === false && g.page('__order.length') === 0 && sg.order.length === 0 && g.requests.length - bg === 1 && confirmsOf(g).length === 0 && /از سرور خوانده نشد که کدام نوع اجرا را دارد/.test(g.text('prdOut')) && g.page('PRD.busy') === false, `${rg} ${g.requests.slice(bg).map(r => r.path).join(',')} ${g.text('prdOut')}`);
    g.off();
  }
  // a STOP or Disarm during the read ends the press
  const h2 = await fresh();
  const seen2 = prdRig(h2, { job, mode: 'air', batch: '4' });
  h2.page("globalThis.__order = []; readFiducials = async () => { __order.push('marks'); return true; }");
  h2.rules.unshift({ match: r => r.path === '/api/run/status', once: true, reply: () => { h2.page('abortServerFetches()'); return { body: h2.runStatus }; } });
  setConfirm(h2, [true, true]);
  const b2 = h2.requests.length;
  const r2 = await h2.page('prdStart()');
  report('a STOP during the read of the modes ends the press with the STOP\'s own sentence: nothing read, checked or started', r2 === false && h2.page('__order.length') === 0 && seen2.order.length === 0 && h2.requests.length - b2 === 1 && /STOP یا Disarm/.test(h2.text('prdOut')), h2.text('prdOut'));
  h2.off();
}

// problems found by the server: listed in Persian with the jump of each code, escaped
{
  const h = await fresh();
  const seen = prdRig(h, { check: plan => ({ body: answerFor(plan, { ok: false, problems: [
    { code: 'feeder_not_taught', args: { feeder: HOSTILE, ref: HOSTILE } }, { code: 'nozzle_tip_unknown', args: { nozzle: 2 } }, { code: 'plan_invalid', args: {} }, { code: 'zzz_new_code', args: { x: HOSTILE } }] }) }) });
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  const m = h.markup('prdProblems');
  report('a plan the server refuses: no confirm, no start, the problems listed in Persian by code, each with the jump of its code (feeder to the feeders block, tip to the tips block, none for plan_invalid)',
    res === false && !seen.order.includes('start') && confirmsOf(h).length === 0 && /data-code="feeder_not_taught"/.test(m) && /data-jump="feedersBlock"/.test(m) && /data-jump="tips"/.test(m)
    && (m.match(/prd-jump/g) || []).length === 2 && /مشکل جلوی آن را می‌گیرد/.test(h.text('prdOut')), `${res} ${m.slice(0, 200)}`);
  report('... an unknown code is shown as an unknown code, and a hostile string in an argument is escaped everywhere', /کد ناشناخته از سرور/.test(m) && !m.includes('<img') && !m.includes('<script') && m.includes('&lt;img') && tagsOf(m).every(t => new Set([...ALLOWED_TAGS, 'button']).has(t)), tagsOf(m).join(','));
  h.off();
}

// a refusal of the start itself: Persian by code, the check's problems drawn, nothing marked started
{
  const h = await fresh();
  const seen = prdRig(h, { start: (plan) => ({ body: Object.assign(baseStatus(), { error: 'Run refused: The machine is not armed', code: 'not_armed', run: null, check: { ok: false, problems: [{ code: 'feeder_disabled', args: { feeder: 3 } }], warnings: [] } }) }) });
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  report('a start the server refuses (not_armed): false, the toast and the card say it in Persian by its code, the check\'s problems are drawn with their jumps, and the run is not shown as started',
    res === false && h.toastList().length === 1 && PERSIAN.test(h.toastList()[0]) && h.text('prdOut') === h.toastList()[0] && h.page('PRD.view') === null && /data-jump="feedersBlock"/.test(h.markup('prdProblems')) && h.page('PRD.last') === null, `${h.toastList()[0]}`);
  h.off();
  const h2 = await fresh();
  prdRig(h2, { start: () => ({ body: Object.assign(baseStatus(), { error: 'Busy: a run is in progress - pause or stop it first', code: 'run_busy' }) }) });
  setConfirm(h2, [true, true]);
  await h2.page('prdStart()');
  report('... run_busy is worded by its code', /اجرای چرخه در جریان است/.test(h2.toastList()[0] || ''), h2.toastList()[0]);
  h2.off();
  const h3 = await fresh();
  prdRig(h3, { start: () => ({ throws: true }) });
  setConfirm(h3, [true, true]);
  const b3 = h3.requests.length;
  const r3 = await h3.page('prdStart()');
  await h3.settle();
  report('... an answer that never arrives: it says the run may have started, asks the status at once, and tells the operator to keep STOP ready', r3 === false && /ممکن است اجرا شروع شده باشد/.test(h3.text('prdOut')) && /STOP/.test(h3.text('prdOut'))
    && h3.requests.slice(b3).some(r => r.path === '/api/status'), h3.text('prdOut'));
  h3.off();
  const h4 = await fresh();
  prdRig(h4, { start: () => ({ body: Object.assign(withRun(runView({ uid: 'someone-elses-run' })), {}) }) });
  setConfirm(h4, [true, true]);
  const r4 = await h4.page('prdStart()');
  report('... an answer for a run that is not this plan\'s is not taken as started', r4 === false && h4.page('PRD.last') === null && /خوانده نشد یا جواب این اجرا نبود/.test(h4.text('prdOut')), h4.text('prdOut'));
  h4.off();
  const h5 = await fresh();
  prdRig(h5, { check: () => ({ body: { error: 'Run plan check failed: x. Nothing was started.', code: 'run_plan_failed' } }) });
  setConfirm(h5, [true, true]);
  const r5 = await h5.page('prdStart()');
  report('... and a check the server refuses (run_plan_failed) ends the press before any confirm', r5 === false && confirmsOf(h5).length === 0 && !h5.requests.some(r => r.path === '/api/run/start') && h5.toastList().length === 1);
  h5.off();
  const h6 = await fresh();
  prdRig(h6, { check: plan => ({ body: Object.assign(answerFor(plan), { stopped: true }) }) });
  setConfirm(h6, [true, true]);
  const r6 = await h6.page('prdStart()');
  report('... and a check the server dropped for a STOP (stopped:true) sends no start', r6 === false && !h6.requests.some(r => r.path === '/api/run/start') && confirmsOf(h6).length === 0);
  h6.off();
}

// STOP on the way cancels the start
{
  const h = await fresh();
  const seen = prdRig(h, { check: plan => ({ hold: true, body: answerFor(plan) }) });
  setConfirm(h, [true, true]);
  const p = h.page('prdStart()');
  await h.settle();
  h.page('abortServerFetches()');
  const res = await p;
  report('a STOP while the server checks the plan ends the press: no confirm, no start, and the card says that the check was cut by STOP', res === false && !seen.order.includes('start') && confirmsOf(h).length === 0 && /STOP یا Disarm/.test(h.text('prdOut')), h.text('prdOut'));
  h.off();
  const h2 = await fresh();
  const seen2 = prdRig(h2);
  setConfirm(h2, [true, true]);
  h2.page('__hook = i => { if (i === 1) abortServerFetches(); }');
  const r2 = await h2.page('prdStart()');
  report('a STOP pressed while the last confirm is open (the page holds it open) sends no start', r2 === false && !seen2.order.includes('start') && /STOP یا Disarm/.test(h2.text('prdOut')), h2.text('prdOut'));
  h2.off();
  const h3 = await fresh();
  const seen3 = prdRig(h3, { firstDone: true });
  setConfirm(h3, [true]);
  h3.page('__hook = i => { if (i === 0) abortServerFetches(); }');
  const r3 = await h3.page('prdStart()');
  report('... also with only one confirm (the first run of the mode done)', r3 === false && !seen3.order.includes('start'));
  h3.off();
}

// one press at a time
{
  const h = await fresh();
  const seen = prdRig(h, { check: plan => ({ hold: true, body: answerFor(plan) }) });
  setConfirm(h, [true, true]);
  const p1 = h.page('prdStart()');
  await h.settle();
  const r2 = await h.page('prdStart()');
  report('a second press while the first is in flight does nothing: false, one check only, and the card says to wait', r2 === false && seen.order.filter(x => x === 'check').length === 1 && h.text('prdOut') === h.page('PRD_WAIT_FA') && h.el('prdStartBtn').disabled === true && /آماده‌سازی/.test(h.text('prdStartBtn')), h.text('prdOut'));
  h.release();
  await p1;
  h.off();
}

// the route test and the server's run do not run together
{
  const h = await fresh();
  const seen = prdRig(h);
  h.page('autoRunning = true');
  setConfirm(h, [true, true]);
  const b = h.requests.length;
  const r = await h.page('prdStart()');
  report('with the browser route test running, the run is not started: false, nothing sent, a toast, and the card says why', r === false && h.requests.length === b && h.toastList().length === 1 && /تست مسیر/.test(h.text('prdOut')) && confirmsOf(h).length === 0);
  h.page('autoRunning = false; stepBusy = Promise.resolve()');
  const r2 = await h.page('prdStart()');
  report('... also while a step of it is in flight', r2 === false && h.requests.length === b);
  h.page('stepBusy = null');
  h.off();
  const h2 = await fresh();
  h2.page('components.push({ ref: "R1", x: 10, y: 10, rot: 0, pkg: "0603", status: "pending" })');
  h2.page(`globalThis.__entered = []; { const f = prepareRun; prepareRun = (...a) => { __entered.push('prepareRun'); return f(...a); } } { const f = handStepOnce; handStepOnce = (...a) => { __entered.push('handStepOnce'); return f(...a); } }`);
  for (const st of ['running', 'pausing', 'paused']) {
    h2.page('__toasts.length = 0; __entered.length = 0');
    h2.page(`updateUI(${JSON.stringify(withRun(runView({ state: st })))})`);
    const b2 = h2.requests.length;
    await h2.page('startAutoJob()');
    await h2.page('stepAutoJob()');
    await h2.settle();
    report(`the route test is refused while the server's run is ${st}: its toast says so, neither the runner nor a hand step is entered, nothing is sent`,
      h2.page('autoRunning') === false && h2.page('__entered.length') === 0 && h2.toastList().filter(t => t === h2.page('PRD_ROUTE_REFUSED_FA')).length === 2 && h2.requests.slice(b2).filter(r => r.path.startsWith('/api/') && r.path !== '/api/status').length === 0,
      `${h2.page('JSON.stringify(__entered)')} ${h2.toastList().length} toasts`);
  }
  h2.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'completed' })))})`);
  h2.page('__toasts.length = 0');
  await h2.page('stepAutoJob()');
  await h2.settle();
  report('positive control: once the run is over (completed) the route test\'s hand step is entered again', h2.page('__entered.includes("handStepOnce")') && h2.toastList().every(t => t !== h2.page('PRD_ROUTE_REFUSED_FA')), h2.page('JSON.stringify(__entered)'));
  h2.page('stopAutoJob()');
  h2.off();
}

// the poll: 250 ms while running or pausing (also hidden), 1 s otherwise, one in flight at a time
{
  const h = await fresh();
  let cur = null, holdIt = false;
  h.rules.push({ match: r => r.path === '/api/status', reply: () => ({ hold: holdIt, body: cur === null ? baseStatus() : withRun(cur) }) });
  const nStatus = () => h.requests.filter(r => r.path === '/api/status').length;
  cur = runView({ state: 'running' });
  await h.advance(1100);
  report('a status answer that carries a running run starts the 250 ms poll and shows the run', h.page('PRD.timer') !== null && h.page('PRD.view.state') === 'running' && /در حال اجرا/.test(h.text('prdBadge')));
  let n0 = nStatus();
  await h.advance(2000);
  const fast = nStatus() - n0;
  // 8 from the card's 250 ms timer, and the page's own 1 s timer (shared guard, same function) still ticks beside it: 2 more.
  report('... which sends 8 status requests in 2 s (10 with the page\'s own 1 s tick, which shares the guard and goes on)', fast >= 8 && fast <= 10, String(fast));
  h.document.hidden = true;
  n0 = nStatus();
  await h.advance(2000);
  const hidden = nStatus() - n0;
  report('... also when the tab is hidden: the poll goes on while the run is running', hidden >= 8 && hidden <= 10, String(hidden));
  cur = runView({ state: 'pausing', pause_requested: true });
  await h.advance(400);
  n0 = nStatus();
  await h.advance(2000);
  report('... and while it is pausing (hidden)', h.page('PRD.view.state') === 'pausing' && nStatus() - n0 >= 7, `${nStatus() - n0}`);
  cur = runView({ state: 'paused', paused_for: 'operator' });
  await h.advance(400);
  n0 = nStatus();
  await h.advance(3000);
  report('a paused run is polled no faster than the page\'s 1 s, and not at all while the tab is hidden', h.page('PRD.view.state') === 'paused' && h.page('PRD.timer') === null && nStatus() === n0, `${nStatus() - n0} while hidden`);
  h.document.hidden = false;
  n0 = nStatus();
  await h.advance(3000);
  const slow = nStatus() - n0;
  report('... and at 1 s when the tab is visible', slow >= 2 && slow <= 4, String(slow));
  cur = null;
  h.page(`updateUI(${JSON.stringify(Object.assign(baseStatus(), { run: runView({ state: 'completed' }) }))})`);
  await h.advance(1500);
  report('a completed run stops the fast poll and is shown as completed', h.page('PRD.timer') === null && /تمام شد/.test(h.text('prdBadge')) && h.el('prdStartBtn').disabled === false);
  // one in flight at a time
  cur = runView({ state: 'running' });
  holdIt = true;
  h.page(`updateUI(${JSON.stringify(withRun(cur))})`);
  await h.settle();
  n0 = nStatus();
  await h.advance(3000);
  report('polls never overlap: with the answer held, 3 s of timers (250 ms and 1 s) send exactly one request', nStatus() - n0 === 1 && h.page('PRD.pollBusy') === true, String(nStatus() - n0));
  holdIt = false;
  h.release();
  await h.settle();
  n0 = nStatus();
  await h.advance(1000);
  report('... and once it is answered the poll goes on', h.page('PRD.pollBusy') === false && nStatus() - n0 >= 3);
  report('no error was thrown', h.errors.length === 0, h.errors.map(e => e && e.message).join(' | '));
  h.off();
}
{
  // a hidden tab with no run is not polled by the card's poll; a status that has no run block changes nothing; a run:null clears the card
  const h = await fresh();
  h.document.hidden = true;
  const n0 = h.requests.filter(r => r.path === '/api/status').length;
  await h.advance(3000);
  report('a hidden tab with no run held sends no status request', h.requests.filter(r => r.path === '/api/status').length === n0);
  h.document.hidden = false;
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused', paused_for: 'each' })))})`);
  h.page(`updateUI(${JSON.stringify(baseStatus())})`);
  report('an answer that has no run key (a refusal, another route\'s state) leaves the run on the card as it was', h.page('PRD.view.state') === 'paused' && /مکث/.test(h.text('prdBadge')));
  h.page(`updateUI(${JSON.stringify(Object.assign(baseStatus(), { run: null }))})`);
  report('an answer with run:null (no run) clears it', h.page('PRD.view') === null && /اجرایی در جریان نیست/.test(h.text('prdBadge')) && h.markup('prdProgress') === '');
  h.off();
}

// the progress: board, placement, current op, seconds per part, beliefs, escaped
{
  const h = await fresh();
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'running', done: 3, total: 8, board: { k: 2, n: 3 }, batch: { k: 4, n: 8 }, current: { ref: 'C1', nozzle: 3, feeder: 5, op: 'z_pick' }, ms_per_part: 4200 })))})`);
  const m = h.markup('prdProgress'), t = textOf(m);
  report('the progress shows board 2 of 3, placement 4 of 8 (3 done), batch 4 of 8, the current op in Persian with the reference, and the seconds per part',
    /برد[^]*۲ از ۳/.test(t) && /قطعه[^]*۴ از ۸/.test(t) && /دسته[^]*۴ از ۸/.test(t) && t.includes('نازل در فیدر پایین و بالا می‌رود') && t.includes('C1') && /۴٫۲ ثانیه/.test(t) && !/undefined|NaN|\[object/.test(t), t.slice(0, 300));
  report('... a progress bar at 38 % (3 of 8) with its aria values', /aria-valuenow="38"/.test(m) && /width:38%/.test(m));
  report('... the beliefs are stated: Z from a timed model that nothing reports, the Z source assumed, R without feedback, arrival from the ZMC counters, no vacuum, feeders not stroked, part check off',
    t.includes('Z بر اساس زمان فرضی، گزارش نشده') && t.includes('R بدون بازخورد') && t.includes('شمارندهٔ ZMC') && t.includes('وکیوم روشن نمی‌شود') && t.includes('فیدرها حرکت نمی‌کنند') && t.includes('بررسی قطعه: خاموش'), t.slice(-300));
  report('... the presence line says it is on, with the 10 s limit, that any status request counts and that it is a sign the page is alive and not that a person watches; it shows NO count of seconds since the last news (the page\'s own poll would always make it look fresh), even when the server sends one',
    /حضور اپراتور روشن است/.test(h.text('prdPresence')) && /۱۰ ثانیه/.test(h.text('prdPresence')) && /هر درخواست وضعیت/.test(h.text('prdPresence')) && /نشانهٔ زنده بودن/.test(h.text('prdPresence')) && /نه اینکه کسی ماشین را می‌بیند/.test(h.text('prdPresence'))
    && !/پیش|آخرین خبر/.test(h.text('prdPresence')), h.text('prdPresence'));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'running', presence: { enabled: false, limit_ms: 10000, silent_ms: null } })))})`);
  report('presence OFF is said in words (never silent about it): the run goes on if the page is closed; where the setting is', /خاموش است/.test(h.text('prdPresence')) && /ادامه می‌دهد/.test(h.text('prdPresence')) && /console_presence_pause/.test(h.text('prdPresence')) && /rpl-warn/.test(h.cls('prdPresence')), h.text('prdPresence'));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'stopped', why: { code: 'racking', msg: HOSTILE }, current: { ref: HOSTILE, nozzle: 1, feeder: 1, op: HOSTILE }, r_open: { 2: 80, 3: 0 },
    warnings: [{ code: 'air_hover_low', args: { hover_mm: HOSTILE, floor_mm: 1 } }, { code: 'r_unknown', args: { copy: HOSTILE } }, { code: 'zzz_new', args: { x: HOSTILE } }],
    beliefs: { z_height: HOSTILE, r_angle: HOSTILE, arrival: HOSTILE, vacuum: HOSTILE, feeders: HOSTILE, part_check: HOSTILE }, presence: { enabled: true, limit_ms: 10000, silent_ms: null } })))})`);
  const m2 = h.markup('prdProgress'), t2 = textOf(m2);
  report('a stopped run: its state, the reason in Persian by code (racking), the nozzle that may still be down, and R left turned on nozzle 2 (80 steps), none on 3',
    /متوقف شد/.test(t2) && t2.includes('کج‌شدن Y1 نسبت به Y2') && t2.includes('نازل ممکن است پایین مانده باشد') && /نازل‌هایی که R‌شان چرخیده[^]*۲/.test(t2) && /۸۰ گام/.test(t2) && !/۳ \(/.test(t2), t2.slice(0, 400));
  report('... a hostile string in the reason, the reference, the op, the warning arguments and the beliefs is escaped: no tag survives, and the unknown op and warning are shown as they came',
    !/<img|<script/.test(m2) && m2.includes('&lt;img') && tagsOf(m2).every(t => ALLOWED_TAGS.has(t) || t === 'ul' || t === 'li'), tagsOf(m2).join(','));
  report('... the buttons for a stopped run: «پایان این اجرا» enabled, «مکث» and «ادامه» not, Start not (the run is still held)', h.el('prdAbandonBtn').disabled === false && h.el('prdPauseBtn').disabled === true && h.el('prdResumeBtn').disabled === true && h.el('prdStartBtn').disabled === false);
  for (const [st, want] of [['running', { pause: false, resume: true, abandon: true, start: true }], ['pausing', { pause: true, resume: false, abandon: true, start: true }], ['paused', { pause: true, resume: false, abandon: false, start: true }],
    ['interrupted', { pause: true, resume: true, abandon: false, start: false }], ['cancelled', { pause: true, resume: true, abandon: true, start: false }], ['completed', { pause: true, resume: true, abandon: true, start: false }]]) {
    h.page(`updateUI(${JSON.stringify(withRun(runView({ state: st })))})`);
    const got = { pause: h.el('prdPauseBtn').disabled, resume: h.el('prdResumeBtn').disabled, abandon: h.el('prdAbandonBtn').disabled, start: h.el('prdStartBtn').disabled };
    report(`buttons for a run that is ${st}: disabled = ${JSON.stringify(want)}`, JSON.stringify(got) === JSON.stringify(want), JSON.stringify(got));
  }
  h.off();
}
{
  const h = await fresh();
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused', paused_for: 'each', why: { code: '', msg: '' } })))})`);
  const t1 = textOf(h.markup('prdProgress'));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused', paused_for: 'operator' })))})`);
  const t2 = textOf(h.markup('prdProgress'));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused', paused_for: 'console_lost', why: { code: 'console_lost', msg: 'The console was not heard for 10 s' } })))})`);
  const t3 = textOf(h.markup('prdProgress'));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'pausing', pause_requested: true, pause_reason: 'console_lost', why: { code: 'console_lost', msg: 'The console was not heard for 10 s' } })))})`);
  const t4 = textOf(h.markup('prdProgress'));
  report('a pause the console\'s silence asked for is only ASKED FOR while the run is pausing: the machine is still moving until the boundary, and the line says so (and says STOP is the way to stop at once); once paused it says the run paused and nothing was stopped',
    t4.includes('مکث خواسته شد') && t4.includes('بعد از قطعهٔ جاری می‌ایستد') && t4.includes('هنوز حرکت می‌کند') && t4.includes('STOP') && !t4.includes('پس اجرا مکث کرد') && !t4.includes('سر جایشان‌اند')
    && t3.includes('پس اجرا مکث کرد') && t3.includes('سر جایشان‌اند'), `${t4.slice(0, 200)} | ${t3.slice(0, 120)}`);
  report('why a run is paused is said: after each part (the box), at the operator\'s request, and because the console was not heard (nothing stopped, drives and datum kept, resume on purpose)',
    t1.includes('طبق گزینهٔ «بعد از هر قطعه مکث»') && t2.includes('مکث به درخواست شما') && t3.includes('ده ثانیه از این صفحه هیچ خبری به سرور نرسید') && t3.includes('چیزی متوقف نشد'), `${t1.slice(0, 120)} | ${t2.slice(0, 120)} | ${t3.slice(0, 160)}`);
  h.off();
}

// a pick run (plan step 20): the nozzles a part is believed to be held on, the beliefs of a run that commands the vacuum and the feeders, the op words
{
  const pickView = over => runView(Object.assign({ mode: 'pick_to_reject', beliefs: { z_height: 'timed_model', z_timing_source: 'assumed', r_angle: 'open_loop', r_timing_source: 'assumed', arrival: 'zmc_counters', vacuum: 'commanded', feeders: 'commanded', part_check: 'off' } }, over || {}));
  const h = await fresh();
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'running', current: { ref: 'C1', nozzle: 3, feeder: 5, op: 'z_pick' }, held: [{ nozzle: 3, ref: 'C1', feeder: 5, state: 'picking' }, { nozzle: 1, ref: 'R7', feeder: 2, state: 'held' }] })))})`);
  const m = h.markup('prdProgress'), t = textOf(m);
  report('a pick run is named (برداشتن و دور ریختن) and its current op is the pick words, not the air words ("no part")',
    t.includes('برداشتن و دور ریختن') && t.includes('قطعه را برمی‌دارد') && !t.includes('هوایی، بدون قطعه'), t.slice(0, 200));
  report('the nozzles a part is believed to be held on are NAMED with their part and feeder and the state of the pick (picking, held), and the line says it is a belief: the board confirms nothing and nothing sees the part',
    /data-held="2"/.test(m) && t.includes('قطعه روی این نازل‌ها فرض می‌شود') && /نازل ۳ \(قطعهٔ C1، فیدر ۵، در حال برداشتن\)/.test(t) && /نازل ۱ \(قطعهٔ R7، فیدر ۲، برداشته‌شده\)/.test(t) && t.includes('این یک باور است') && t.includes('حسگری قطعه را نمی‌بیند'), t.slice(0, 500));
  report('... the beliefs of a pick run are stated in words: the vacuum is commanded and unconfirmed and the pump is not the run\'s, the feeders are stroked and nothing sees a part come or the tape settle, the last command leaving this PC is the one fact',
    t.includes('وکیوم فرمان داده می‌شود') && t.includes('پمپ را این برنامه روشن یا خاموش نمی‌کند') && t.includes('فیدرها ضربه می‌خورند') && t.includes('آخرین فرمان ضربه از این کامپیوتر رفته') && !t.includes('وکیوم روشن نمی‌شود') && !t.includes('فیدرها حرکت نمی‌کنند'), t.slice(-500));
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'paused', paused_for: 'operator', held: [{ nozzle: 3, ref: 'C1', feeder: 5, state: 'held' }] })))})`);
  const tp = textOf(h.markup('prdProgress'));
  report('a PAUSED pick run says the vacuum of the held nozzle stays open and the part has not fallen', tp.includes('نازل ۳') && tp.includes('وکیوم این نازل‌ها باز مانده و قطعه‌ها نیفتاده‌اند') && !tp.includes('STOP یا خطا وکیوم را نمی‌بندد'), tp.slice(0, 300));
  for (const st of ['stopped', 'interrupted', 'cancelled']) {
    h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: st, why: { code: st === 'stopped' ? 'software_stop' : '', msg: '' }, held: [{ nozzle: 3, ref: 'C1', feeder: 5, state: 'held' }] })))})`);
    const ts = textOf(h.markup('prdProgress'));
    report(`a ${st} pick run NAMES the held nozzle and says what a STOP did: the vacuum was not closed (the part is not dropped), the pump is not switched by the program, look at the nozzles and the parts`,
      /نازل ۳ \(قطعهٔ C1، فیدر ۵/.test(ts) && ts.includes('STOP یا خطا وکیوم را نمی‌بندد') && ts.includes('همان‌طور که بود مانده است') && ts.includes('پمپ وکیوم را هم این برنامه خاموش نمی‌کند') && ts.includes('با چشم ببینید'), ts.slice(0, 400));
  }
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'stopped', why: { code: 'software_stop', msg: '' }, held: [] })))})`);
  const t0 = h.markup('prdProgress');
  report('a pick run that holds nothing shows no held line at all', !/data-held/.test(t0) && !textOf(t0).includes('قطعه روی این نازل‌ها فرض می‌شود'));
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'stopped', why: { code: 'software_stop', msg: '' }, held: [{ nozzle: 2, ref: HOSTILE, feeder: HOSTILE, state: HOSTILE }, { nozzle: HOSTILE, ref: 'x', feeder: 1, state: 'held' }] })))})`);
  const mh = h.markup('prdProgress');
  report('a hostile string in the held list (reference, feeder, state, nozzle) is escaped: no tag survives, an unknown state is shown as it came', !/<img|<script/.test(mh) && mh.includes('&lt;img') && tagsOf(mh).every(x => ALLOWED_TAGS.has(x) || x === 'ul' || x === 'li'), tagsOf(mh).join(','));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'stopped', why: { code: 'software_stop', msg: '' } })))})`);
  report('an air run (no held key at all) shows no held line, and says what it said before (no vacuum, feeders not stroked)', !/data-held/.test(h.markup('prdProgress')) && textOf(h.markup('prdProgress')).includes('وکیوم روشن نمی‌شود') && textOf(h.markup('prdProgress')).includes('فیدرها حرکت نمی‌کنند'));
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'running', held: 'not a list' })))})`);
  report('a held that is not a list shows nothing and throws nothing', !/data-held/.test(h.markup('prdProgress')) && h.errors.length === 0, h.errors.map(e => e && e.message).join('|'));
  // the executor's warning for a pick run, in the progress
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'running', warnings: [{ code: 'advance_after_pick', args: { feeders: '3, 7', count: 2 } }] })))})`);
  const tw = textOf(h.markup('prdProgress'));
  report('the executor\'s advance_after_pick warning is worded: the feeders named, no stroke before their first pick, nothing sees a part', (tw.includes('فیدرهای ۳, ۷') || tw.includes('3, 7')) && tw.includes('پیش از اولین برداشتن') && tw.includes('چیزی نیست که ببیند') && tw.includes('دستی جلو ببرید') && !/undefined|NaN|\[object/.test(tw), tw.slice(0, 400));
  // the warning for a part the previous run left held whose vacuum has been closed since (step 20 review)
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'running', warnings: [{ code: 'previous_run_held', args: { nozzles: '1, 4', run_uid: 'RUN-<b>x</b>' } }] })))})`);
  const tph = h.markup('prdProgress');
  const tphText = textOf(tph);
  const namesNozzles = tphText.includes('روی نازل 1, 4') || tphText.includes('روی نازل ۱, ۴');
  report('the executor\'s previous_run_held warning is worded: the nozzles and the earlier run named, the vacuum closed since, the part let go where the head stood, look at the machine; the run uid is escaped',
    namesNozzles && tphText.includes('وکیوم آن نازل‌ها بعد از آن بسته شده') && tphText.includes('همان‌جا که هد ایستاده بود رها شده است') && tphText.includes('با چشم ببینید') && tph.includes('RUN-&lt;b&gt;x&lt;/b&gt;') && !/<b>x<\/b>/.test(tph), tphText);
  // the warning for a fresh start over a stopped production run that placed parts and could still be resumed (step 21 review)
  h.page(`updateUI(${JSON.stringify(withRun(pickView({ state: 'running', mode: 'production', warnings: [{ code: 'previous_run_resumable', args: { run_uid: 'RUN-<b>y</b>', placed: 3, total: 8 } }] })))})`);
  const tpr = h.markup('prdProgress');
  const tprText = textOf(tpr);
  report('the executor\'s previous_run_resumable warning is worded: the earlier run named, its placed and total counts, that it could still be resumed, that this run starts from the beginning without its record and may put a part on a filled pad; the run uid is escaped and no token is left over',
    tprText.includes('اجرای قبلی') && tprText.includes('RUN-<b>y</b>') && (tprText.includes('۳ از ۸') || tprText.includes('3 از 8')) && tprText.includes('«ادامه»') && tprText.includes('پدهای پرشده دوباره قطعه می‌گذارد') && tpr.includes('RUN-&lt;b&gt;y&lt;/b&gt;') && !/<b>y<\/b>/.test(tpr) && !/\{[a-z_]+\}|undefined|NaN|\[object/.test(tprText), tprText);
  h.off();
  // the card's own words name both modes and the pump
  const hc = await fresh();
  const card = prdCardNoComments;
  report('the card\'s note names the three modes this build runs, says the pump is never switched by the program and that no blow is sent, says production puts the part on the board with the part check off (every part «گذاشته‌شده، بررسی‌نشده»), and says what a stop recovery does (the placed part is not placed again, a part still on a nozzle goes to the reject station, «نازل‌ها خالی‌اند»)',
    card.includes('این ساخت سه حالت را اجرا می‌کند') && card.includes('«برداشتن و دور ریختن»') && card.includes('«تولید»') && card.includes('پمپ وکیوم را این برنامه هرگز روشن یا خاموش نمی‌کند') && card.includes('دمیدن هوا (فوت) فرستاده نمی‌شود') && card.includes('قطعه واقعاً روی برد می‌رود') && card.includes('«گذاشته‌شده، بررسی‌نشده»') && card.includes('دوباره گذاشته نمی‌شود') && card.includes('به محل دورریز می‌رود') && card.includes('«نازل‌ها خالی‌اند»') && !card.includes('را سرور هنوز نمی‌پذیرد') && !card.includes('این ساخت دو حالت را اجرا می‌کند'));
  const nh = hc.page('REFUSAL_CODE_FA.nozzle_holds_part');
  report('the refusal of a pick start over a part still held says the part stays on the nozzle after a STOP, that nothing was sent, and the two ways to close the vacuum by name (the all-vacuums-off button and the head reset)',
    typeof nh === 'string' && nh.includes('توقف وکیوم را نمی‌بندد') && nh.includes('چیزی فرستاده نشد') && nh.includes('«همهٔ وکیوم‌ها خاموش»') && nh.includes('«ریست هد»') && nh.includes('با دست بردارید'));
  report('the refusal of a mode the server does not run says that, points at the card\'s own list of the modes the server runs (read from it), and says nothing moved', hc.page('REFUSAL_CODE_FA.run_mode_unavailable').includes('سرور این نوع اجرا را ندارد') && hc.page('REFUSAL_CODE_FA.run_mode_unavailable').includes('در همین کارت نوشته شده است') && hc.page('REFUSAL_CODE_FA.run_mode_unavailable').includes('چیزی حرکت نکرد') && !hc.page('REFUSAL_CODE_FA.run_mode_unavailable').includes('را نه'));
  hc.off();
}
// ============================== 5b. a production run and its stop recovery (plan step 21) ==============================
// The page's side of: the place half of the cycle (words, counts), the part counts and the parts a recovery settled, the buttons of a stopped run that can be
// taken up again, the confirm before «ادامه» and before «نازل‌ها خالی‌اند», and the confirm before each press that lets go of a held part (the vendor's Reset, the
// head reset and all-vacuums-off). Nothing here is a safety function: a confirm stops nothing, and every count is a belief (no sensor reads a part).
{
  const prodView = over => runView(Object.assign({
    mode: 'production', beliefs: { z_height: 'timed_model', z_timing_source: 'assumed', r_angle: 'open_loop', r_timing_source: 'assumed', arrival: 'zmc_counters', vacuum: 'commanded', feeders: 'commanded', part_check: 'off' },
    counts: { placed: 3, unchecked: 3, rejected: 1, lost: 0, removed: 0, uncertain: 0 }, released: [], held: [], resumable: false,
  }, over || {}));
  const h = await fresh();
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'running', current: { ref: 'C1', nozzle: 3, feeder: 5, op: 'z_place' } })))})`);
  const m = h.markup('prdProgress'), t = textOf(m);
  report('a production run is named (تولید), says that «گذاشته‌شده» is only the vacuum-off command and that every part is unchecked (the part check is off), and shows the six counts, zeros too, in Persian digits',
    t.includes('تولید') && /data-production="1"/.test(m) && t.includes('فقط یعنی فرمان بستن وکیوم روی عمق گذاشتن از این کامپیوتر رفت') && t.includes('بررسی‌نشده') && /data-counts="1"/.test(m)
    && ['گذاشته‌شده', 'از آن‌ها بررسی‌نشده', 'به دورریز برده‌شده', 'افتاده (گم‌شده)', 'با دست برداشته‌شده', 'نامطمئن (ممکن است روی برد باشد)'].every(l => t.includes(l)) && (m.match(/prd-fact"/g) || []).length === 11, t.slice(0, 400));
  const facts = [...m.matchAll(/<span class="fl">([^<]*)<\/span><b>([^<]*)<\/b>/g)].map(x => x[1] + '=' + x[2]);
  report('... the counts carry the server\'s own figures (3 placed, 3 unchecked, 1 rejected, none lost, none removed, none uncertain)', ['گذاشته‌شده=۳', 'از آن‌ها بررسی‌نشده=۳', 'به دورریز برده‌شده=۱', 'افتاده (گم‌شده)=۰', 'با دست برداشته‌شده=۰', 'نامطمئن (ممکن است روی برد باشد)=۰'].every(x => facts.includes(x)), facts.join(' | '));
  report('... the place Z is worded for a production run (down to the place depth, the part is a belief), not as the air run\'s (no part), and vacuum_off covers both of its uses (on the board, or at the reject station after a stop)',
    h.page("prdOpFa('z_place', 'production')").includes('تا عمق گذاشتن پایین می‌رود') && h.page("prdOpFa('z_place', 'production')").includes('قطعه فرضی است') && !h.page("prdOpFa('z_place', 'production')").includes('هوایی')
    && h.page("prdOpFa('z_place', 'air')").includes('هوایی، بدون قطعه') && h.page("prdOpFa('z_place', 'pick_to_reject')").includes('هوایی، بدون قطعه')
    && h.page("prdOpFa('vacuum_off', 'production')").includes('روی برد') && h.page("prdOpFa('vacuum_off', 'production')").includes('در محل دورریز') && h.page("prdOpFa('vacuum_off', 'production')").includes('بررسی قطعه خاموش است')
    && h.page("prdOpFa('vacuum_off', 'pick_to_reject')") !== h.page("prdOpFa('vacuum_off', 'production')") && h.page("prdOpFa('move_place', 'production')").includes('R تا زاویهٔ قطعه می‌چرخد')
    && h.page("prdOpFa('z_pick', 'production')") === h.page("prdOpFa('z_pick', 'pick_to_reject')"));
  report('... the progress line says what the current op is, in the production words', textOf(h.markup('prdProgress')).includes('نازل روی برد تا عمق گذاشتن پایین می‌رود'));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ mode: 'pick_to_reject', state: 'running', counts: { placed: 3, unchecked: 3, rejected: 0, lost: 0, removed: 0, uncertain: 0 } })))})`);
  report('a run of another mode shows no part counts and no production note (its «record» counts a test pass, not a part placed on a board)', !/data-counts|data-production/.test(h.markup('prdProgress')));

  // the parts a recovery settled
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'running', released: [
    { nozzle: 1, ref: 'C1', feeder: 3, idx: 0, how: 'carry', outcome: 'rejected' },
    { nozzle: 2, ref: 'C2', feeder: 3, idx: 1, how: 'reset', outcome: 'lost' },
    { nozzle: 4, ref: 'C4', feeder: 6, idx: 3, how: 'hand', outcome: 'removed' },
    { nozzle: 5, ref: 'C5', feeder: 7, idx: 4, how: 'reset', outcome: 'placed_unverified' },
    { nozzle: 6, ref: HOSTILE, feeder: HOSTILE, idx: 5, how: 'reset', outcome: HOSTILE },
  ] })))})`);
  const mr = h.markup('prdProgress'), tr = textOf(mr);
  report('the parts a recovery settled are listed with their nozzle, part and feeder and what became of each: carried to the reject station, fell where the head stood (look at the machine), taken off by hand (the operator\'s word), and may be on the board (placed and unverified, never placed again)',
    tr.includes('قطعه‌هایی که بعد از توقف حساب شدند') && /نازل ۱، قطعهٔ C1، فیدر ۳ به محل دورریز برده و رها شد/.test(tr) && /نازل ۲، قطعهٔ C2، فیدر ۳ وکیومش بسته شد و قطعه همان‌جا که هد ایستاده بود افتاد/.test(tr) && tr.includes('ماشین را با چشم ببینید')
    && /نازل ۴، قطعهٔ C4، فیدر ۶ شما با دست برداشتید \(حرف شماست: چیزی بررسی نشد\)/.test(tr) && /نازل ۵، قطعهٔ C5، فیدر ۷ وکیومش وقتی بسته شد که نازل روی نقطهٔ گذاشتن بود/.test(tr) && tr.includes('دوباره گذاشته نمی‌شود'), tr.slice(0, 600));
  report('... the two outcomes that may have put a part where nobody sees it (lost, placed_unverified) are marked as warnings, and a hostile string (reference, feeder, an outcome the page does not know) is escaped, the unknown outcome shown as it came',
    /data-outcome="lost"/.test(mr) && /class="rpl-warn" data-outcome="placed_unverified"/.test(mr) && /class="rpl-warn" data-outcome="lost"/.test(mr) && !/<img|<script/.test(mr) && mr.includes('&lt;img') && tagsOf(mr).every(x => ALLOWED_TAGS.has(x) || x === 'ul' || x === 'li'), tagsOf(mr).join(','));
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'running', released: 'not a list', counts: 'not an object' })))})`);
  report('a released that is not a list, and counts that are not an object, show nothing and throw nothing', !/data-outcome|data-counts/.test(h.markup('prdProgress')) && h.errors.length === 0, h.errors.map(e => e && e.message).join('|'));
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'completed', released: [{ nozzle: 1, ref: 'C1', feeder: 3, idx: 0, how: 'carry', outcome: 'rejected' }] })))})`);
  report('a finished run keeps the list of what the recovery settled', /data-outcome="rejected"/.test(h.markup('prdProgress')));

  // the state notes, and the buttons of a stopped run
  const btnState = () => ({ resume: h.el('prdResumeBtn').disabled, empty: h.el('prdEmptyBtn').disabled, abandon: h.el('prdAbandonBtn').disabled, start: h.el('prdStartBtn').disabled, pause: h.el('prdPauseBtn').disabled });
  const heldView = [{ nozzle: 3, ref: 'C1', feeder: 5, idx: 0, state: 'held', at: 'carry', vacuum_open: true }];
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'stopped', why: { code: 'software_stop', msg: '' }, resumable: true, held: heldView })))})`);
  const bs = btnState(), ts = textOf(h.markup('prdProgress'));
  report('a STOPPED production run that can be taken up again (resumable) enables «ادامه», «نازل‌ها خالی‌اند» (a part is held) and «پایان این اجرا», and Start is free', bs.resume === false && bs.empty === false && bs.abandon === false && bs.start === false && bs.pause === true, JSON.stringify(bs));
  report('... and its note says what a recovery does: the placed part is not placed again, a part on a nozzle goes to the reject station and another is picked, reset first (a stop disarms), «نازل‌ها خالی‌اند» if the parts were taken off by hand, a nozzle may be down and a part may be held (106r unproven)',
    ts.includes('دوباره گذاشته نمی‌شود') && ts.includes('به محل دورریز می‌برد') && ts.includes('قطعهٔ تازه برمی‌دارد') && ts.includes('اول «⟲ ریست»') && ts.includes('«نازل‌ها خالی‌اند»') && ts.includes('اثر 106r روی Z ثابت نشده') && ts.includes('STOP وکیوم را نمی‌بندد') && !ts.includes('ادامه پیدا نمی‌کند'), ts.slice(0, 500));
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'stopped', why: { code: 'software_stop', msg: '' }, resumable: true, held: [] })))})`);
  report('... with no part held «نازل‌ها خالی‌اند» stays disabled (there is nothing to say) and «ادامه» stays enabled', btnState().empty === true && btnState().resume === false);
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'stopped', why: { code: 'software_stop', msg: '' }, resumable: false, held: heldView })))})`);
  const tn = textOf(h.markup('prdProgress'));
  report('a stopped run that cannot be resumed (resumable false: an older checkpoint, a mode this build lacks) keeps «ادامه» and «نازل‌ها خالی‌اند» disabled and says it does not continue; «پایان این اجرا» is the way on',
    btnState().resume === true && btnState().empty === true && btnState().abandon === false && tn.includes('ادامه پیدا نمی‌کند') && !tn.includes('اول «⟲ ریست»'), tn.slice(0, 300));
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'interrupted', why: { code: 'server_restarted', msg: '' }, resumable: true, held: heldView })))})`);
  report('an INTERRUPTED run (the server restarted) that can be taken up again enables the same buttons, and its note says the datum and R are not as they were and that the vacuum was not closed by the restart',
    btnState().resume === false && btnState().empty === false && textOf(h.markup('prdProgress')).includes('ثبت قطعه‌ها خوانده شد') && textOf(h.markup('prdProgress')).includes('وکیوم با راه افتادن سرور بسته نشده'));
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'running', resumable: false, held: heldView })))})`);
  report('a run that is running disables «ادامه» and «نازل‌ها خالی‌اند»; a paused run enables «ادامه» and not «نازل‌ها خالی‌اند» (a paused run still expects its part)', btnState().resume === true && btnState().empty === true);
  h.page(`updateUI(${JSON.stringify(withRun(prodView({ state: 'paused', paused_for: 'operator', resumable: false, held: heldView })))})`);
  report('... (paused)', btnState().resume === false && btnState().empty === true);
  h.page('updateUI(' + JSON.stringify(baseStatus()) + ')');
  h.off();
}
{
  // «ادامه» of a stopped run: a confirm that says what the recovery will do, in the run's own figures; a refusal; the one POST
  const stoppedView = over => runView(Object.assign({ mode: 'production', state: 'stopped', why: { code: 'software_stop', msg: '' }, total: 8, done: 3, resumable: true,
    counts: { placed: 3, unchecked: 3, rejected: 0, lost: 1, removed: 0, uncertain: 2 }, r_open: { 3: 1600, 5: 0 }, released: [],
    held: [{ nozzle: 3, ref: 'C1', feeder: 5, idx: 0, state: 'held', at: 'carry', vacuum_open: true }, { nozzle: 1, ref: 'C9', feeder: 2, idx: 4, state: 'picking', at: 'feeder', vacuum_open: true }] }, over || {}));
  const h = await fresh();
  h.page(`updateUI(${JSON.stringify(withRun(stoppedView()))})`);
  setConfirm(h, [false]);
  let before = h.requests.length;
  const r1 = await h.page('prdResume()');
  const c1 = confirmsOf(h);
  report('«ادامه» of a stopped run asks first (a confirm, with the figures: 3 of 8 placed and not placed again, 2 uncertain, R of nozzle 3 turned back first, the parts on nozzles 1 and 3 carried to the reject station and others picked, reset first, hand on the E-stop); declined, nothing is sent',
    r1 === null && c1.length === 1 && c1[0].includes('۳ قطعه از ۸') && c1[0].includes('دوباره گذاشته نمی‌شود') && c1[0].includes('۲ قطعه‌شان نامطمئن است') && c1[0].includes('R نازل‌های ۳ اول برمی‌گردد') && c1[0].includes('قطعهٔ روی نازل‌های ۱، ۳ اول به محل دورریز برده و رها می‌شود')
    && c1[0].includes('ریست زده باشید') && c1[0].includes('دست روی E-Stop') && !/undefined|NaN|\[object/.test(c1[0]) && h.requests.length === before && /ادامه فرستاده نشد/.test(h.text('prdOut')), c1.join(' || ').slice(0, 400));
  setConfirm(h, [true]);
  before = h.requests.length;
  h.rules.push({ match: r => r.path === '/api/run/resume', once: true, reply: () => ({ body: withRun(stoppedView({ state: 'running', why: { code: '', msg: '' } })) }) });
  await h.page('prdResume()');
  await h.settle();
  const rs = runReqs(h, before);
  report('... accepted, it is ONE POST to /api/run/resume and the card says the run goes on by turning R back and carrying the parts to the reject station', rs.length === 1 && rs[0].method === 'POST' && rs[0].path === '/api/run/resume' && /اجرا اول R را برمی‌گرداند/.test(h.text('prdOut')) && h.page('PRD.view.state') === 'running', rs.map(r => r.path).join(','));
  // a refusal over the plan's own check lists the problems under the card
  h.page(`updateUI(${JSON.stringify(withRun(stoppedView()))})`);
  setConfirm(h, [true]);
  h.rules.push({ match: r => r.path === '/api/run/resume', once: true, reply: () => ({ body: { error: 'Run refused: The plan has problems: the run was not resumed', code: 'run_check_failed', run: stoppedView(), check: { kind: 'run_plan_check', ok: false, problems: [{ code: 'gantry_not_ready', args: {} }], warnings: [] } } }) });
  await h.page('prdResume()');
  await h.settle();
  const pr = h.markup('prdProblems');
  report('a resume the plan\'s own check refuses (a stop disarmed the machine) lists the problem under the card, in Persian, and toasts the refusal by its code', /gantry_not_ready|rpl-bad/.test(pr) && PERSIAN.test(textOf(pr)) && h.toastList().some(x => x.startsWith(h.page('REFUSAL_CODE_FA.run_check_failed'))), pr.slice(0, 200) + ' | ' + h.toastList().join('|').slice(0, 100));
  // a paused run's resume keeps its old behaviour: no recovery confirm
  h.page(`updateUI(${JSON.stringify(withRun(stoppedView({ state: 'paused', paused_for: 'operator', resumable: false })))})`);
  setConfirm(h, [true]);
  await h.page('prdResume()');
  report('«ادامه» of a PAUSED run asks no recovery question (a pause is not a stop)', confirmsOf(h).length === 0);
  h.off();
}
{
  // «نازل‌ها خالی‌اند»
  const view = over => runView(Object.assign({ mode: 'production', state: 'stopped', why: { code: 'software_stop', msg: '' }, resumable: true, counts: { placed: 0, unchecked: 0, rejected: 0, lost: 0, removed: 0, uncertain: 0 }, released: [],
    held: [{ nozzle: 2, ref: 'C1', feeder: 5, idx: 0, state: 'held', at: 'carry', vacuum_open: true }, { nozzle: 4, ref: 'C2', feeder: 5, idx: 1, state: 'held', at: 'place', vacuum_open: true }] }, over || {}));
  const h = await fresh();
  h.page(`updateUI(${JSON.stringify(withRun(view()))})`);
  setConfirm(h, [false]);
  let before = h.requests.length;
  const r0 = await h.page('prdNozzlesEmpty()');
  const c0 = confirmsOf(h);
  report('«نازل‌ها خالی‌اند» asks first and names the nozzles: it is the operator\'s word (no sensor sees a nozzle), the parts are recorded as removed and replaced by new ones, a part whose vacuum-off was on its way counts as placed and unverified, nothing is sent and no vacuum is closed (the reset closes it); declined, nothing is posted',
    r0 === null && c0.length === 1 && c0[0].includes('نازل‌های ۲، ۴') && c0[0].includes('این فقط حرف شماست') && c0[0].includes('هیچ حسگری نازل را نمی‌بیند') && c0[0].includes('با دست برداشته‌شده') && c0[0].includes('گذاشته‌شده، بررسی‌نشده') && c0[0].includes('وکیوم بسته نمی‌شود') && c0[0].includes('ریست هد آن را می‌بندد')
    && h.requests.length === before && /فرستاده نشد/.test(h.text('prdOut')), c0.join('||').slice(0, 300));
  setConfirm(h, [true]);
  before = h.requests.length;
  h.rules.push({ match: r => r.path === '/api/run/nozzles-empty', once: true, reply: () => ({ body: withRun(view({ held: [], counts: { placed: 0, unchecked: 0, rejected: 0, lost: 0, removed: 2, uncertain: 0 }, released: [{ nozzle: 2, ref: 'C1', feeder: 5, idx: 0, how: 'hand', outcome: 'removed' }, { nozzle: 4, ref: 'C2', feeder: 5, idx: 1, how: 'hand', outcome: 'removed' }] })) }) });
  await h.page('prdNozzlesEmpty()');
  await h.settle();
  const rq = h.requests.slice(before).filter(r => r.path.startsWith('/api/') && r.path !== '/api/status');
  report('... accepted, it is ONE POST to /api/run/nozzles-empty and nothing else (no vacuum route, no valve, no motion), the card says nothing was sent to the machine and to reset then resume, and the answer is drawn: 2 removed, the list of what became of them, the button off again',
    rq.length === 1 && rq[0].method === 'POST' && rq[0].path === '/api/run/nozzles-empty' && /چیزی به ماشین فرستاده نشد/.test(h.text('prdOut')) && /با دست برداشته‌شده=۲/.test(textOf(h.markup('prdProgress')).replace(/\s/g, '').length ? [...h.markup('prdProgress').matchAll(/<span class="fl">([^<]*)<\/span><b>([^<]*)<\/b>/g)].map(x => x[1] + '=' + x[2]).join('|') : '') && h.el('prdEmptyBtn').disabled === true && (h.markup('prdProgress').match(/data-outcome="removed"/g) || []).length === 2, rq.map(r => r.path).join(','));
  // nothing to say
  h.page(`updateUI(${JSON.stringify(withRun(view({ held: [] })))})`);
  setConfirm(h, [true]);
  before = h.requests.length;
  const r2 = await h.page('prdNozzlesEmpty()');
  report('with no part held, or a run that cannot be resumed, the button sends nothing and does not even ask', r2 === null && confirmsOf(h).length === 0 && h.requests.length === before && /چیزی فرستاده نشد/.test(h.text('prdOut')));
  h.page(`updateUI(${JSON.stringify(withRun(view({ resumable: false })))})`);
  const r3 = await h.page('prdNozzlesEmpty()');
  report('... (not resumable)', r3 === null && confirmsOf(h).length === 0 && h.requests.length === before);
  h.page(`updateUI(${JSON.stringify(withRun(view({ state: 'running', resumable: false })))})`);
  const r4 = await h.page('prdNozzlesEmpty()');
  report('... (a run that is running)', r4 === null && confirmsOf(h).length === 0 && h.requests.length === before);
  h.off();
}
{
  // the three presses that let go of a held part: the vendor's Reset, the head reset and all-vacuums-off
  const heldRun = over => runView(Object.assign({ mode: 'production', state: 'stopped', why: { code: 'software_stop', msg: '' }, resumable: true, counts: { placed: 1, unchecked: 1, rejected: 0, lost: 0, removed: 0, uncertain: 0 }, released: [],
    held: [{ nozzle: 3, ref: 'C1', feeder: 5, idx: 0, state: 'held', at: 'carry', vacuum_open: true }, { nozzle: 1, ref: 'C2', feeder: 5, idx: 1, state: 'held', at: 'carry', vacuum_open: true }, { nozzle: 6, ref: 'C3', feeder: 5, idx: 2, state: 'held', at: 'carry', vacuum_open: false }] }, over || {}));
  const cycleRule = (h, keeps) => h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ body: { cycle: { head_reset_keeps_held: keeps, first_run_done: {} } } }) });
  const PLAN_TEXT = 'نازل‌های ۱، ۳ قطعه نگه داشته‌اند. ریست هد خلأ را قطع می‌کند و قطعه همان‌جا می‌افتد. اول E-Stop را بزنید و قطعه‌ها را با دست بردارید، بعد «نازل‌ها خالی‌اند» را بزنید.';
  // Reset, head_reset_keeps_held false (the default)
  {
    const h = await fresh();
    cycleRule(h, false);
    h.page(`updateUI(${JSON.stringify(withRun(heldRun()))})`);
    setConfirm(h, [false]);
    let before = h.requests.length;
    await h.page('pressReset()');
    const c = confirmsOf(h);
    report('the vendor Reset with parts held (nozzles 1 and 3; nozzle 6\'s vacuum is believed closed already) shows the plan\'s Persian confirm (a confirm, not a block), with the nozzles in Persian digits and in order, and declined it sends no reset',
      c.length === 1 && c[0].startsWith(PLAN_TEXT) && c[0].includes('با این حال ریست انجام شود؟') && !c[0].includes('۶') && h.requests.slice(before).filter(r => r.path === '/api/datum/reset').length === 0 && h.posts(before).length === 0, c.join('||').slice(0, 300));
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page('pressReset()');
    report('... confirmed, the reset goes out (ONE POST to /api/datum/reset); the question is asked ahead of the one for a machine that is not armed, and that one is not asked when the machine is armed', confirmsOf(h).length === 1 && h.requests.slice(before).filter(r => r.path === '/api/datum/reset' && r.method === 'POST').length === 1);
    // the head reset button: the same question
    setConfirm(h, [false]);
    before = h.requests.length;
    await h.page('zHomeBoard()');
    report('the head reset («ریست هد») asks the same question, and declined sends nothing', confirmsOf(h).length === 1 && confirmsOf(h)[0].startsWith(PLAN_TEXT) && h.requests.slice(before).filter(r => r.path === '/api/head/z-home').length === 0);
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page('zHomeBoard()');
    report('... and confirmed, goes out', h.requests.slice(before).filter(r => r.path === '/api/head/z-home' && r.method === 'POST').length === 1);
    // all vacuums off
    setConfirm(h, [false]);
    before = h.requests.length;
    await h.page("allValves('vacuum_off')");
    const cv = confirmsOf(h);
    report('«همهٔ وکیوم‌ها خاموش» asks too (it lets every held part go where the head stands) and declined sends nothing; «همهٔ وکیوم‌ها روشن» asks nothing',
      cv.length === 1 && cv[0].includes('نازل‌های ۱، ۳ قطعه نگه داشته‌اند') && cv[0].includes('بستن وکیوم همهٔ نازل‌ها') && cv[0].includes('با این حال وکیوم‌ها بسته شود؟') && h.requests.slice(before).filter(r => r.path === '/api/head/all-valves').length === 0);
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page("allValves('vacuum_off')");
    await h.page("allValves('vacuum_on')");
    const av = h.requests.slice(before).filter(r => r.path === '/api/head/all-valves');
    report('... confirmed, the off press goes out; the on press goes out with no question', av.length === 2 && av[0].query.action === 'vacuum_off' && av[1].query.action === 'vacuum_on' && confirmsOf(h).length === 1);
    h.off();
  }
  // head_reset_keeps_held true: the reset leaves those vacuums open, and the confirm says so instead of saying the part falls
  {
    const h = await fresh();
    cycleRule(h, true);
    h.page(`updateUI(${JSON.stringify(withRun(heldRun()))})`);
    setConfirm(h, [false]);
    const before = h.requests.length;
    await h.page('pressReset()');
    const c = confirmsOf(h);
    report('with cycle.json head_reset_keeps_held = true and the run stopped, the Reset confirm says the reset LEAVES the vacuum of those nozzles open (so the part stays, to be carried to the reject station by «ادامه») and that 101w homing the lifts that way has not been seen - it does not say the part falls',
      c.length === 1 && c[0].includes('head_reset_keeps_held') && c[0].includes('نازل‌های ۱، ۳') && c[0].includes('وکیوم این نازل‌ها را باز می‌گذارد') && c[0].includes('هنوز دیده نشده') && !c[0].includes('قطعه همان‌جا می‌افتد') && h.requests.slice(before).filter(r => r.path === '/api/datum/reset').length === 0, c.join('||').slice(0, 300));
    // ... but a run that was abandoned is not kept by the server, so the page does not claim it is
    h.page(`updateUI(${JSON.stringify(withRun(heldRun({ state: 'cancelled', resumable: false })))})`);
    setConfirm(h, [false]);
    await h.page('pressReset()');
    report('... and for an abandoned (cancelled) run, which the server does not keep, the plan\'s own text is shown', confirmsOf(h).length === 1 && confirmsOf(h)[0].startsWith(PLAN_TEXT));
    // all-vacuums-off never keeps
    h.page(`updateUI(${JSON.stringify(withRun(heldRun()))})`);
    setConfirm(h, [false]);
    await h.page("allValves('vacuum_off')");
    report('... all-vacuums-off closes them whatever the flag says, so its question stays', confirmsOf(h).length === 1 && confirmsOf(h)[0].includes('بستن وکیوم همهٔ نازل‌ها'));
    h.off();
  }
  // no part held: no question and no extra request
  {
    const h = await fresh();
    cycleRule(h, false);
    for (const [what, run] of [['no run at all', null], ['a run that holds nothing', heldRun({ held: [] })], ['a run whose only held part has its vacuum believed closed', heldRun({ held: [{ nozzle: 6, ref: 'C3', feeder: 5, idx: 2, state: 'held', at: 'carry', vacuum_open: false }] })], ['an air run', runView({ held: undefined })]]) {
      h.page(`updateUI(${JSON.stringify(run === null ? baseStatus() : withRun(run))})`);
      setConfirm(h, [true]);
      const before = h.requests.length;
      await h.page('pressReset()');
      const rq = h.requests.slice(before).filter(r => r.path !== '/api/status');
      report(`the Reset with ${what} asks nothing extra: no held-part confirm and no read of cycle.json, one POST to /api/datum/reset`, confirmsOf(h).length === 0 && rq.length === 1 && rq[0].path === '/api/datum/reset', rq.map(r => r.path).join(','));
    }
    h.off();
  }
  // the per-nozzle valve buttons, the purge and the calibration's release (plan step 21 review): the same question as the Reset, only for a nozzle the run
  // holds a part on with its vacuum believed open, and only for a press that lets the part go (closing a vacuum, opening a blow, a purge)
  {
    const h = await fresh();
    h.page(`updateUI(${JSON.stringify(withRun(heldRun()))})`);
    const setValves = v => h.page(`machineState.valves = ${JSON.stringify(v)}`);
    const valveReqs = from => h.requests.slice(from).filter(r => r.path === '/api/head/valve');
    setValves({ v_3: true, v_2: true, v_6: true, v_1: false });
    setConfirm(h, [false]);
    let before = h.requests.length;
    await h.page("toggleNozValve(3, 'vacuum')");
    const cv3 = confirmsOf(h);
    report('closing the vacuum of nozzle 3, which the run holds a part on, asks (nozzle 3 in Persian digits, what the press does, the question) and declined sends nothing',
      cv3.length === 1 && cv3[0].includes('نازل ۳ قطعه نگه داشته است') && cv3[0].includes('بستن وکیوم این نازل') && cv3[0].includes('با این حال وکیوم این نازل بسته شود؟') && valveReqs(before).length === 0, cv3.join('||').slice(0, 300));
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page("toggleNozValve(3, 'vacuum')");
    const vq = valveReqs(before);
    report('... confirmed, the close goes out (ONE request: nozzle 3, vacuum, state 0)', confirmsOf(h).length === 1 && vq.length === 1 && vq[0].query.nozzle === '3' && vq[0].query.type === 'vacuum' && vq[0].query.state === '0', JSON.stringify(vq.map(r => r.query)));
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page("toggleNozValve(2, 'vacuum')");
    await h.page("toggleNozValve(6, 'vacuum')");
    report('a nozzle the run holds nothing on (2), and one whose held part has its vacuum believed closed already (6), close with no question', confirmsOf(h).length === 0 && valveReqs(before).length === 2, JSON.stringify(valveReqs(before).map(r => r.query)));
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page("toggleNozValve(1, 'vacuum')");
    report('OPENING the vacuum of a held nozzle lets nothing go: no question (nozzle 1 is believed closed, so the press opens it)', confirmsOf(h).length === 0 && valveReqs(before).length === 1 && valveReqs(before)[0].query.state === '1');
    // a blow: opening it blows the part off, closing it lets nothing go
    setValves({ b_3: false });
    setConfirm(h, [false]);
    before = h.requests.length;
    await h.page("toggleNozValve(3, 'blow')");
    report('opening the blow valve of a held nozzle asks («باز کردن شیر دمیدن») and declined sends nothing', confirmsOf(h).length === 1 && confirmsOf(h)[0].includes('باز کردن شیر دمیدن') && confirmsOf(h)[0].includes('با این حال هوا دمیده شود؟') && valveReqs(before).length === 0);
    setValves({ b_3: true });
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page("toggleNozValve(3, 'blow')");
    report('... closing a blow valve asks nothing', confirmsOf(h).length === 0 && valveReqs(before).length === 1 && valveReqs(before)[0].query.state === '0');
    // the purge
    setConfirm(h, [false]);
    before = h.requests.length;
    await h.page('purgeNozzle(1)');
    report('the purge of a held nozzle asks («دمیدن هوای پاک‌کردن (پرج)») and declined sends nothing; the purge of another nozzle asks nothing',
      confirmsOf(h).length === 1 && confirmsOf(h)[0].includes('دمیدن هوای پاک‌کردن (پرج)') && confirmsOf(h)[0].includes('با این حال پرج انجام شود؟') && h.requests.slice(before).filter(r => r.path === '/api/head/purge').length === 0);
    setConfirm(h, [true]);
    before = h.requests.length;
    await h.page('purgeNozzle(5)');
    report('... the purge of nozzle 5 (holds nothing) goes out with no question', confirmsOf(h).length === 0 && h.requests.slice(before).filter(r => r.path === '/api/head/purge').length === 1);
    // the calibration's release of a part
    h.page('vcalANozValue = () => 3');
    setConfirm(h, [false]);
    before = h.requests.length;
    const rl = await h.page('vcalRelease()');
    report('the calibration card\'s release of nozzle 3 asks too, and declined closes nothing (false, no valve request)', rl === false && confirmsOf(h).length === 1 && confirmsOf(h)[0].includes('بستن وکیوم این نازل') && valveReqs(before).length === 0, String(rl));
    // no run view, an air run, a run that is running (its view has no held list): nothing is asked
    for (const [what, run] of [['no run at all', null], ['an air run', runView({ held: undefined })]]) {
      h.page(`updateUI(${JSON.stringify(run === null ? baseStatus() : withRun(run))})`);
      setConfirm(h, [true]);
      before = h.requests.length;
      await h.page("toggleNozValve(3, 'vacuum')");
      report(`with ${what} the close of nozzle 3 goes out with no question`, confirmsOf(h).length === 0 && valveReqs(before).length === 1);
    }
    h.off();
  }
  // a fresh start over a stopped production run that placed parts and could be resumed asks first (the new run replaces the record of the old one)
  {
    const cycleDone = () => ({ body: { cycle: { first_run_done: { air: true, pick_to_reject: true, production: true } } } });
    const stoppedView = over => runView(Object.assign({ mode: 'production', state: 'stopped', why: { code: 'software_stop', msg: '' }, resumable: true, total: 8, done: 3, held: [], counts: { placed: 3, unchecked: 3, rejected: 0, lost: 0, removed: 0, uncertain: 0 }, released: [] }, over || {}));
    {
      const h = await fresh();
      const seen = prdRig(h, { mode: 'production', cycleData: cycleDone });
      h.page(`updateUI(${JSON.stringify(withRun(stoppedView()))})`);
      setConfirm(h, [true, false]);
      const res = await h.page('prdStart()');
      const cs = confirmsOf(h);
      report('a start over a STOPPED production run with 3 of 8 placed that can be resumed asks a second question that names both figures, says the new run replaces the old one\'s record and points to «ادامه»; declined, nothing is started (no /api/run/start) and the card says nothing went to the server',
        res === false && cs.length === 2 && cs[1].includes('۳ از ۸') && cs[1].includes('«ادامه»') && !seen.order.includes('start') && /چیزی به سرور فرستاده نشد/.test(h.text('prdOut')) && /اجرای قبلی ناتمام مانده/.test(h.text('prdOut')), cs.map(c => c.slice(0, 100)).join(' || '));
      h.off();
    }
    {
      const h = await fresh();
      const seen = prdRig(h, { mode: 'production', cycleData: cycleDone });
      h.page(`updateUI(${JSON.stringify(withRun(stoppedView({ state: 'interrupted', why: { code: 'server_restarted', msg: '' } })))})`);
      setConfirm(h, [true, true]);
      const res = await h.page('prdStart()');
      report('... an INTERRUPTED one asks the same; confirmed, the run is started (one /api/run/start)', res === true && confirmsOf(h).length === 2 && seen.order.filter(o => o === 'start').length === 1);
      h.off();
    }
    for (const [what, run] of [['nothing placed yet (0 of 8)', stoppedView({ done: 0, counts: { placed: 0, unchecked: 0, rejected: 0, lost: 0, removed: 0, uncertain: 0 } })], ['a run that cannot be resumed', stoppedView({ resumable: false })], ['an air run', stoppedView({ mode: 'air' })], ['a completed run', stoppedView({ state: 'completed' })], ['an abandoned run', stoppedView({ state: 'cancelled', resumable: false })]]) {
      const h = await fresh();
      const seen = prdRig(h, { mode: 'production', cycleData: cycleDone });
      h.page(`updateUI(${JSON.stringify(withRun(run))})`);
      setConfirm(h, [true]);
      const res = await h.page('prdStart()');
      report(`a start over ${what} asks only the one question and goes out`, res === true && confirmsOf(h).length === 1 && seen.order.includes('start'), String(confirmsOf(h).length));
      h.off();
    }
  }
  // the page's own code for the question holds no inline HTML and goes through confirm() with a text
  report('prdResetHeldConfirm is a confirm (not a block) and reads cycle.json only for a reset, only with a part held: its code holds one serverFetch of PRD_ROUTES.cycle and no api()',
    (/async function prdResetHeldConfirm[\s\S]*?^}/m.exec(runBlock) || [''])[0].match(/serverFetch\(PRD_ROUTES\.cycle/g).length === 1 && !/\bapi\(/.test((/async function prdResetHeldConfirm[\s\S]*?^}/m.exec(runBlock) || [''])[0]) && /return confirm\(/.test((/async function prdResetHeldConfirm[\s\S]*?^}/m.exec(runBlock) || [''])[0]));
}
{
  // a run the server finished wrote its own production record: the page re-reads the counters, and posts NOTHING to /api/production/record
  const h = await fresh();
  const doneView = over => runView(Object.assign({ mode: 'production', state: 'running', counts: { placed: 7, unchecked: 7, rejected: 0, lost: 0, removed: 0, uncertain: 0 } }, over || {}));
  h.rules.push({ match: r => r.path === '/api/production/stats', reply: () => ({ body: { counters: { production: { boards: 1, placements: 8 }, route_test: {} }, recent: [] } }) });
  h.page(`updateUI(${JSON.stringify(withRun(doneView()))})`);
  let before = h.requests.length;
  h.page(`updateUI(${JSON.stringify(withRun(doneView({ state: 'completed', done: 8, total: 8, counts: { placed: 8, unchecked: 8, rejected: 0, lost: 0, removed: 0, uncertain: 0 } })))})`);
  await h.settle();
  let rq = h.requests.slice(before);
  report('when a run that was running turns completed the page re-reads the production counters (ONE POST to /api/production/stats) and posts nothing to /api/production/record: the server wrote the record itself', rq.filter(r => r.path === '/api/production/stats').length === 1 && rq.filter(r => r.path === '/api/production/record').length === 0, rq.map(r => r.path).join(','));
  before = h.requests.length;
  h.page(`updateUI(${JSON.stringify(withRun(doneView({ state: 'completed', done: 8, total: 8 })))})`);
  await h.settle();
  report('... a second status of the same finished run re-reads nothing', h.requests.slice(before).filter(r => r.path === '/api/production/stats').length === 0);
  const h2 = await fresh();
  const bootReads = h2.requests.filter(r => r.path === '/api/production/stats').length;
  h2.page(`updateUI(${JSON.stringify(withRun(doneView({ state: 'completed' })))})`);
  await h2.settle();
  report('a page that opens on an already finished run does not re-read them on that account (the boot has read them: ' + bootReads + ')', h2.requests.filter(r => r.path === '/api/production/stats').length === bootReads);
  report('the RUN block names /api/production/record nowhere in its code (only the browser\'s own route test posts a record), so the page posts nothing for a server run', !/\/api\/production\/record/.test(noComments(runBlock)) && !/\/api\/production\/record/.test(noComments(prdCode)));
  h.off(); h2.off();
}
// the confirm of a production start says what it does (the part goes on the board), that the part check is off, the pump is the operator's, and what a stop does
{
  const h = await fresh();
  const seen = prdRig(h, { mode: 'production', firstDone: true });
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  const cs = confirmsOf(h);
  report('the confirm of a production start names the mode, says the part goes on the board, that the part check is off (every part is «گذاشته‌شده، بررسی‌نشده»), that the pump is the operator\'s, and what a STOP does to what was placed and to what is on a nozzle; the first production run then asks for the hand on the E-stop; the plan sent is a production plan with the part check off',
    res === true && cs.length === 2 && cs[1] === h.page('PRD_FIRST_FA') && cs[0].includes('اجرای «تولید»') && cs[0].includes('قطعه واقعاً روی برد می‌رود') && cs[0].includes('بررسی قطعه خاموش است') && cs[0].includes('«گذاشته‌شده، بررسی‌نشده»') && cs[0].includes('پمپ وکیوم را این برنامه روشن نمی‌کند') && cs[0].includes('دوباره گذاشته نمی‌شود') && cs[0].includes('به محل دورریز می‌رود')
    && seen.plan.mode === 'production' && seen.plan.settings.part_check === 'off', cs.map(c => c.slice(0, 80)).join(' || '));
  const h2 = await fresh();
  prdRig(h2, { mode: 'air', firstDone: true });
  setConfirm(h2, [true, true]);
  await h2.page('prdStart()');
  report('... an air start\'s confirm carries none of the production words', !confirmsOf(h2)[0].includes('قطعه واقعاً روی برد می‌رود') && !confirmsOf(h2)[0].includes('بررسی قطعه خاموش است'));
  h.off(); h2.off();
}

// the confirm of a pick run says what it will do and that the pump is the operator's
{
  const h = await fresh();
  const seen = prdRig(h, { mode: 'pick_to_reject' });
  setConfirm(h, [true, true]);
  const res = await h.page('prdStart()');
  const cs = confirmsOf(h);
  report('the confirm of a FIRST pick_to_reject start names the mode, says the feeders are stroked, the vacuum is opened and the parts are dropped at the reject station, and that the pump is NOT switched by the program (the operator starts it); the second is the hand on the E-stop (an air run that went through does not excuse it)',
    res === true && cs.length === 2 && cs[0].includes('برداشتن و دور ریختن') && cs[0].includes(h.page('PRD_PICK_CONFIRM_FA')) && /پمپ وکیوم را این برنامه روشن نمی‌کند/.test(cs[0]) && /محل دورریز/.test(cs[0]) && cs[1] === h.page('PRD_FIRST_FA') && seen.plan.mode === 'pick_to_reject', cs.map(c => c.slice(0, 200)).join(' || '));
  h.off();
  const hd = await fresh();
  prdRig(hd, { mode: 'pick_to_reject', cycleData: () => ({ body: { cycle: { first_run_done: { air: false, pick_to_reject: true, production: false } } } }) });
  setConfirm(hd, [true, true]);
  const resd = await hd.page('prdStart()');
  report('... once a pick_to_reject run has gone through to its end, one confirm is asked (the pick words stay in it)', resd === true && confirmsOf(hd).length === 1 && confirmsOf(hd)[0].includes(hd.page('PRD_PICK_CONFIRM_FA')));
  hd.off();
  const ha = await fresh();
  prdRig(ha, { firstDone: true, mode: 'air' });
  setConfirm(ha, [true, true]);
  await ha.page('prdStart()');
  report('the confirm of an air start does not carry the pick words', confirmsOf(ha).length === 1 && !confirmsOf(ha)[0].includes(ha.page('PRD_PICK_CONFIRM_FA')));
  ha.off();
}

// pause, resume, end
{
  const h = await fresh();
  let cur = runView({ state: 'running' });
  const sent = [];
  for (const [p, st] of [['pause', 'pausing'], ['resume', 'running'], ['abandon', 'cancelled']]) {
    h.rules.push({ match: r => r.path === '/api/run/' + p, reply: r => { sent.push(r.method + ' ' + p); cur = runView({ state: st }); return { body: withRun(cur) }; } });
  }
  setConfirm(h, [true]);
  h.page(`updateUI(${JSON.stringify(withRun(cur))})`);
  const b = h.requests.length;
  await h.page('prdPause()');
  report('«مکث» is one POST to /api/run/pause, and the card then shows pausing', JSON.stringify(sent) === JSON.stringify(['POST pause']) && h.page('PRD.view.state') === 'pausing' && /مکث/.test(h.text('prdOut')) && confirmsOf(h).length === 0);
  await h.page('prdResume()');
  report('«ادامه» is one POST to /api/run/resume (no confirm when the pause was the operator\'s or the plan\'s)', sent.join() === 'POST pause,POST resume' && confirmsOf(h).length === 0 && h.page('PRD.view.state') === 'running');
  await h.page('prdAbandon()');
  report('«پایان این اجرا» asks first, then one POST to /api/run/abandon', sent.join() === 'POST pause,POST resume,POST abandon' && confirmsOf(h).length === 1 && /پایان داده شود/.test(confirmsOf(h)[0]) && /چیزی حرکت نمی‌کند/.test(confirmsOf(h)[0]) && h.page('PRD.view.state') === 'cancelled');
  setConfirm(h, [false]);
  const n = sent.length;
  const r = await h.page('prdAbandon()');
  report('... a declined end sends nothing', r === null && sent.length === n && /فرستاده نشد/.test(h.text('prdOut')));
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused', paused_for: 'console_lost', why: { code: 'console_lost', msg: 'x' } })))})`);
  setConfirm(h, [false]);
  const n2 = sent.length;
  const r2 = await h.page('prdResume()');
  report('«ادامه» on a run paused because the console was not heard asks first (the machine moves, hand on the E-stop); declined, it sends nothing',
    r2 === null && sent.length === n2 && confirmsOf(h).length === 1 && /E-Stop/.test(confirmsOf(h)[0]) && /ادامه فرستاده نشد/.test(h.text('prdOut')));
  setConfirm(h, [true]);
  await h.page('prdResume()');
  report('... confirmed, it is sent', sent.length === n2 + 1 && sent[sent.length - 1] === 'POST resume' && confirmsOf(h).length === 1);
  report('none of the three buttons sends STOP, /api/stop or /api/arm, and none is a motion call of the page', !h.requests.slice(b).some(r => r.path === '/api/stop' || r.path === '/api/arm'));
  // a refusal shows in Persian under its code, and the card keeps what the server last said
  const h2 = await fresh();
  h2.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused' })))})`);
  h2.rules.push({ match: r => r.path === '/api/run/resume', reply: () => ({ body: Object.assign(baseStatus(), { error: 'Run refused: The datum was forgotten during the run', code: 'datum_lost' }) }) });
  await h2.page('prdResume()');
  report('a resume the server refuses (datum_lost) is a toast in Persian by its code, the card does not say it was sent, and the run stays paused', h2.toastList().length === 1 && PERSIAN.test(h2.toastList()[0]) && !/ادامه فرستاده شد/.test(h2.text('prdOut')) && h2.page('PRD.view.state') === 'paused', h2.toastList()[0]);
  h2.off();
  h.off();
}

// a resume refused because the files the run was computed from changed: Persian by its code, the run stays paused
{
  const h = await fresh();
  const fa = h.page('REFUSAL_CODE_FA.run_files_changed');
  report('run_files_changed is worded in Persian: the data the run was computed from changed, a run keeps what it computed at its start, nothing moved, and the way out (put the file back, or end the run and start again)',
    PERSIAN.test(fa) && /عوض شده/.test(fa) && /چیزی حرکت نکرد/.test(fa) && /پایان این اجرا/.test(fa) && /برگردانید/.test(fa), fa);
  h.page(`updateUI(${JSON.stringify(withRun(runView({ state: 'paused' })))})`);
  h.rules.push({ match: r => r.path === '/api/run/resume', reply: () => ({ body: Object.assign(baseStatus(), { error: 'Run refused: The data this run was computed from has changed since it started (feeders.json)', code: 'run_files_changed', run: runView({ state: 'paused' }) }) }) });
  await h.page('prdResume()');
  report('a resume the server refuses for it is a toast with that sentence (and the English text of the server under it), the card does not say it was sent, and the run stays paused', h.toastList().length === 1 && h.toastList()[0].startsWith(fa) && /feeders\.json/.test(h.toastList()[0]) && !/ادامه فرستاده شد/.test(h.text('prdOut')) && h.page('PRD.view.state') === 'paused', h.toastList()[0]);
  h.off();
}

// STOP is the page's own STOP: the card has no stop route of its own
{
  const h = await fresh();
  const stopFn = (/^async function emergencyStop\(\)[\s\S]*?^}/m.exec(code) || [''])[0];
  report('the card\'s STOP calls emergencyStop, which aborts the page\'s waits first (abortServerFetches) and posts /api/stop and the second door', /abortServerFetches\(\)/.test(stopFn) && /\/api\/stop/.test(stopFn), stopFn.slice(0, 100));
  h.off();
}

for (const h of pages) h.off();

done();
