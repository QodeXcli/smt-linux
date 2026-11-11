// Offline test of the page's REACH block and card: which nozzle can pick from which feeder, and the refusal of a feeder/nozzle pair
// that cannot be reached. The head carries the nozzles side by side, so nozzle n's tip is over a pocket P only with the gantry at
// G = (P - top_link) - offset_n, rounded to the micron (.NET Math.Round(x, 3), half to even); a G outside the soft limits (the limits
// themselves allowed) is a pair that cannot pick. The block reads the calibration and the taught pockets, draws the card in the feeders
// tab, marks and refuses pairs in the placement table, and refuses an assignment as a whole. The page's one inline script runs
// unchanged in a node vm against a stand-in DOM, a fake clock and a fake server that answers on localhost:8080 only. Nothing is
// contacted and nothing moves.
//
//   node scripts/test_reach_page.mjs [path/to/index.html]
//
// What it proves: the card and the block are in the page once each; the block reads exactly two routes (GET only, through serverFetch),
// writes nothing and moves nothing; the rounding is half-even like the server's; a pair is reachable on the limit itself and not a
// micron past it, after rounding; both ends of the bank cost different nozzles (nozzle 1 loses the high-X feeders, the high-numbered
// nozzles lose the low-X ones) and the card says which; a pair the numbers cannot judge (no top_link, no offset, no pocket, no limits,
// the old frame) is shown as «؟» and is not refused; an assignment that makes an unreachable pair is refused as a whole, with a fresh
// read first and nothing changed, for the nozzle, for the feeder, for a group and for the manual form; clearing is never refused.
//
// And the owner's declared physical facts (the feeders stand 1 to 40 on one side and 41 to 80 on the other, 41 facing 1 and 80 facing 40; on each side
// nozzle 8 cannot reach the first six and nozzle 1 the last seven, i.e. 1 to 6 and 41 to 46, 34 to 40 and 74 to 80, 2026-10-28): they are
// refused whatever the arithmetic says (before any read, with nothing readable, with the geometry agreeing, disagreeing, partly agreeing,
// refusing for another reason or unable to tell, with the pocket not taught), on their exact edges and not beside them; the card says for
// each whether the arithmetic agrees (it falls off the very end of the X travel the declaration describes), and the Rust planner's list
// (smt-planner/src/reach.rs) and the server's (Get-DeclaredReach in webui-server.ps1) are the same list, read out of their sources here; the
// server's run check and its nozzle-to-feeder move are shown to ask it (their behaviour is tested in scripts/test_run_plan.ps1 and
// scripts/test_cycle_data.ps1).
//
// WARNING Nothing here is a safety function. A green run says the page does the arithmetic the server does and refuses what it should; it
// says nothing about where a tip really is, about a mechanical reason a nozzle must not pick from a feeder, or about the PowerShell side
// beyond reading the server's list out of its text. The standing residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to
// reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the
// soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height
// is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser, and anything on the machine.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));

let failures = 0;
function report(name, ok, detail) {
  if (ok) console.log(`PASS ${name}`);
  else { console.log(`FAIL ${name}` + (detail ? ` (${detail})` : '')); failures++; }
}
function done() {
  console.log(`failures: ${failures}`);
  process.exit(failures ? 1 : 0);
}
const uniq = a => [...new Set(a)].sort();
const PERSIAN = /[؀-ۿ]/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');

const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'D1', datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    limits: { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20, y_max_safe_mm: 500 }, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
async function bootPage() {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];
  const held = [];
  const confirms = [];
  const alerts = [];
  const answer = { value: true };
  const byId = new Map();
  const status = baseStatus();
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
      body: opts.body === undefined ? null : String(opts.body), at: clock.now };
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
    confirm: m => { confirms.push(String(m)); return answer.value; }, alert: m => { alerts.push(String(m)); }, prompt: () => null,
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
    requests, errors, rules, clock, settle, advance, document, confirms, alerts, answer, status,
    page: expr => vm.runInContext(expr, ctx),
    release: () => held.splice(0).forEach(f => f()),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    markup: id => String(document.getElementById(id).innerHTML),
    text: id => String(document.getElementById(id).textContent),
    cls: id => String(document.getElementById(id).className || ''),
    gets: from => requests.slice(from || 0).filter(r => r.path === '/api/nozzle/tip-preview'),
    posts: from => requests.slice(from || 0).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status'),
  };
  return h;
}

// ============================== the data the fake server holds ==============================
// Nozzle offsets in X from nozzle 1 (the factory table's pitch); the top camera is 10 mm / 20 mm from nozzle 1. Soft limits 20..660, 20..500.
const OFF_X = [0, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8];
const calOf = (over = {}) => {
  const c = {
    offset_frame: 'nozzle_1', top_link: { x_mm: 10, y_mm: 20, source: 'imprint, top camera' },
    nozzles: Object.fromEntries(OFF_X.map((x, i) => [String(i + 1), { id: i + 1, letter: 'ABCDEFGH'[i], offset_x_mm: x, offset_y_mm: 0, calibrated: i < 2, offset_source: i < 2 ? 'bottom camera' : 'factory seed' }])),
  };
  return Object.assign(c, over);
};
const rec = (x, y, datum = 'D1') => ({ x_mm: x, y_mm: y, datum_id: datum });
// Two sides, 1 to 40 and 41 to 80, alike along X (41 faces 1, 80 faces 40): on each side the first six feeders sit at x 100 (nozzles 5 to 8 cannot
// get over them) and the last seven at x 690 (nozzle 1 cannot), feeder 10 is exactly on the limit for nozzle 5, 22 and 62 are not taught, and
// feeder 2 was taught under another datum.
function feedersOf() {
  const m = {};
  for (let f = 1; f <= 80; f++) {
    if (f === 22 || f === 62) continue;
    const own = f <= 40 ? f : f - 40;   // the number on its own side
    m[String(f)] = own <= 6 ? rec(100, 200, f === 2 ? 'D0' : 'D1') : f === 10 ? rec(116.7, 200) : own >= 34 ? rec(690, 200) : rec(300, 200);
  }
  return m;
}
const viewOf = feeders => ({ file: 'cycle.json', cycle: {}, board: {}, nozzle_count: 8, feeders: { feeder_count: 80, feeders } });
process.setMaxListeners(100);
const pageRuns = [];
// A page whose fake server holds h.cal and h.view (a body, or { throws } / { garbage } as the harness' replies).
async function fresh(opts = {}) {
  const h = await bootPage();
  pageRuns.push(h);
  h.cal = opts.cal === undefined ? calOf() : opts.cal;
  h.view = opts.view === undefined ? viewOf(feedersOf()) : opts.view;
  const reply = v => (v && (v.throws || v.garbage) ? v : { body: clone(v) });
  h.rules.push({ match: r => r.path === '/api/calibration/get', reply: () => reply(h.cal) });
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => reply(h.view) });
  h.bootEnd = h.requests.length;
  return h;
}
const reads = (h, from = 0) => h.requests.slice(from).filter(r => r.path === '/api/calibration/get' || r.path === '/api/cycle/data');
const comp = (ref, feeder, nozzle, extra = {}) => Object.assign({ ref, val: '100n', pkg: '0402', x: 1, y: 2, rot: 0, side: 'top', skip: false, feeder, nozzle, verified: false }, extra);
const setComps = (h, list) => h.page(`components.length = 0; components.push(...${JSON.stringify(list)}); renderPlacementTable();`);
const pairs = h => h.page('components.map(c => [c.feeder, c.nozzle])');

// ============================== the page: the card and the block as built ==============================
const tabFeeders = html.indexOf('<div class="view-panel" id="tab-feeders">');
const cardAt = html.indexOf('<div class="card" id="reachCard">');
report('the feeders tab has the card «کدام نازل از کدام فیدر می‌تواند بردارد» once, after the tip preview card and before the feeders card',
  (html.match(/\sid="reachCard"/g) || []).length === 1 && cardAt > html.indexOf('id="tpvCard"') && cardAt < html.indexOf('id="fdhCard"') && cardAt > tabFeeders);
// The card's own markup, up to the next card: the nozzle coverage card (S3) now stands between this card and the feeders-and-heights card.
const reachEnd = [html.indexOf('<!-- ======================= NOZZLE COVERAGE', cardAt), html.indexOf('<!-- ======================= FEEDERS AND HEIGHTS', cardAt)].filter(i => i > 0).sort((a, b) => a - b)[0];
const cardHtml = html.slice(cardAt, reachEnd);
report('... it has the badge «فقط محاسبه», the reload button, the read time, the status line and the two tables, and no data-motion, no write button',
  cardHtml.includes('فقط محاسبه') && cardHtml.includes('onclick="reachReload()"') && cardHtml.includes('id="reachAt"') && cardHtml.includes('id="reachOut"')
  && cardHtml.includes('id="reachNozzleBody"') && cardHtml.includes('id="reachFeederBody"') && !/data-motion/.test(cardHtml) && (cardHtml.match(/<button/g) || []).length === 1);
report('... and says in the card that it moves nothing and writes nothing, and that only the travel limit is known (no other mechanical obstacle)',
  cardHtml.includes('چیزی را حرکت نمی‌دهد و نمی‌نویسد') && cardHtml.includes('مانع مکانیکی دیگری'));
const b0 = code.indexOf('// === REACH BEGIN ===');
const b1 = code.indexOf('// === REACH END ===');
const blk = code.slice(b0, b1);
const blkCode = blk.replace(/\/\/[^\n]*/g, '');
report('the block is found between its markers, after the tip-go block and before the run-plan block', b0 > code.indexOf('// === TIPGO END ===') && b1 > b0 && b1 < code.indexOf('// === RPL BEGIN ==='));
const routes = uniq([...blkCode.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block names exactly two routes, /api/calibration/get and /api/cycle/data (found: ' + routes.join(', ') + '), both read with GET through serverFetch',
  JSON.stringify(routes) === JSON.stringify(['/api/calibration/get', '/api/cycle/data']) && (blkCode.match(/serverFetch\(/g) || []).length === 1 && /method: 'GET'/.test(blkCode));
report('... it sends no POST, never a bare fetch or api(), moves nothing (no pageMotion, no jog, no moveto, no nozzle Z) and writes no file or storage',
  !/method: 'POST'/.test(blkCode) && !/\bfetch\(/.test(blkCode.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(blkCode) && !/pageMotion|PAGE_MOTION|jogNozZ|moveCameraTo|\/api\/(jog|moveto|head|pump|run|feeder)|localStorage|sessionStorage|writeFile/.test(blkCode));
report('... no timer of its own, no eval; markup is written only to the two table bodies',
  !/\bset(Interval|Timeout)\b|document\.write|\beval\(|new Function|insertAdjacentHTML|outerHTML/.test(blkCode)
  && [...blkCode.matchAll(/(\w+)\.innerHTML\s*=/g)].every(m => ['nb', 'fb'].includes(m[1])));
report('the block restates the residuals (single-channel E-stop and the only stop to reach all three controllers, EDM, 106r, racking, vendor boards) and says it is not a safety function',
  /single-channel/.test(blk) && /only stop\s*(\/\/\s*)?known to reach all three controllers/.test(blk) && /EDM/.test(blk) && /106r/.test(blk) && /racking/.test(blk) && /acknowledge nothing/.test(blk) && /not a safety function/.test(blk));
report('the block uses the same rule as the server: (P - top_link) - offset, rounded half to even to 3 places, limits inclusive',
  /reachRound3\(\(p\.x - fr\.top\.x\) - o\.x\)/.test(blkCode) && /gx < L\.x_min/.test(blkCode) && /gx > L\.x_max/.test(blkCode) && /gy < L\.y_min/.test(blkCode) && /gy > L\.y_max/.test(blkCode) && /fl % 2 === 0/.test(blkCode));
report('the tab hooks: opening the placement tab and the feeders tab read (setTab)', /if \(name === 'placement'\) \{ drawPCB\(\); reachEnsure\(true\); \}/.test(code) && /if \(name === 'feeders'\) reachShown\(\);/.test(code));
report('the placement table uses the marks: both lists get the other half of the pair and the nozzle cell gets the badge',
  /feederOptions\(c\.feeder, c\.nozzle\)/.test(code) && /nozzleOptions\(c\.nozzle, c\.feeder\)\}<\/select>\$\{reachBadge\(c\)\}/.test(code));
const asg = code.slice(code.indexOf('async function assignFeederNozzle('), code.indexOf('function toggleComponentSkip('));
report('assignFeederNozzle is async: it reads fresh (reachEnsure(true)) BEFORE it changes anything, and the change comes after the refusal',
  /await reachEnsure\(true\)/.test(asg) && asg.indexOf('await reachEnsure(true)') < asg.indexOf('o[field] = v') && asg.indexOf('reachRefuseText') < asg.indexOf('o[field] = v') && /return;\s*\n\s*\}\s*\n\s*\}/.test(asg));

// ============================== 1. boot, and the arithmetic itself ==============================
{
  const h = await fresh();
  report('the page runs its inline script in the vm with no uncaught error, and the block has read nothing at boot (no read in flight, none done, no /api/cycle/data request)', h.errors.length === 0 && h.page('REACH.read') === false && h.page('REACH.loading') === null && reads(h).filter(r => r.path === '/api/cycle/data').length === 0, h.errors.map(e => String(e && e.message)).join(' | '));
  const v = h.page('[reachRound3(0.0625), reachRound3(0.1875), reachRound3(-0.0625), reachRound3(-0.1875), reachRound3(20), reachRound3(19.9996), reachRound3(19.9994), reachRound3(16.699999999999999)]');
  report('reachRound3 rounds half to EVEN like .NET Math.Round(x, 3): 0.0625 -> 0.062, 0.1875 -> 0.188, -0.0625 -> -0.062, -0.1875 -> -0.188; and ordinary values as usual',
    JSON.stringify(v) === JSON.stringify([0.062, 0.188, -0.062, -0.188, 20, 20, 19.999, 16.7]), JSON.stringify(v));
}

// --- 2. the pair rule on its edges ---
{
  const f = feedersOf();
  f['11'] = rec(29.9996, 200);   // nozzle 1: G = 19.9996, which the server rounds to 20 before it compares
  f['12'] = rec(29.9994, 200);   // nozzle 1: G = 19.9994 -> 19.999: a micron outside
  f['13'] = rec(300, 25);        // G_y = 5 for every nozzle: Y, low end
  f['14'] = rec(300, 530);       // G_y = 510: Y, high end
  f['15'] = rec(670, 200);       // nozzle 1: G_x = 660 exactly (high end, on the limit)
  f['16'] = rec(670.0004, 200);  // G_x = 660.0004 -> 660
  f['17'] = rec(670.0006, 200);  // G_x = 660.0006 -> 660.001
  const h = await fresh({ view: viewOf(f) });
  await h.page('reachEnsure(true)');
  const st = (n, ff) => h.page(`reachPair(${n}, ${ff}).state`);
  report('nozzle 5 on feeder 10 stands exactly on the low limit (G = 20) and reaches; feeder 10 for nozzle 6 does not', st(5, 10) === 'ok' && st(6, 10) === 'no', [st(5, 10), st(6, 10)].join());
  report('rounding comes before the comparison, as in the server: G 19.9996 -> 20 reaches, G 19.9994 -> 19.999 does not (nozzle 1, feeders 11 and 12)', st(1, 11) === 'ok' && st(1, 12) === 'no', [st(1, 11), st(1, 12)].join());
  report('the high limit is inclusive too: G 660 and 660.0004 reach, 660.0006 (-> 660.001) does not (nozzle 1, feeders 15 to 17)', st(1, 15) === 'ok' && st(1, 16) === 'ok' && st(1, 17) === 'no', [st(1, 15), st(1, 16), st(1, 17)].join());
  const y13 = h.page('reachPair(3, 13)'), y14 = h.page('reachPair(3, 14)');
  report('Y is judged too: feeder 13 is 15 mm short of the low Y limit, feeder 14 is 10 mm over the high one, each with its own axis and side',
    y13.state === 'no' && y13.violations.length === 1 && y13.violations[0].axis === 'Y' && y13.violations[0].side === 'min' && y13.violations[0].short === 15
    && y14.state === 'no' && y14.violations[0].axis === 'Y' && y14.violations[0].side === 'max' && y14.violations[0].short === 10, JSON.stringify([y13, y14]));
  const both = h.page('reachPair(8, 1)');
  report('a pair short on X reports the shortfall in mm (nozzle 8, feeder 1: G -64.8, 84.8 short of 20), and says in Persian which way',
    both.state === 'no' && both.gx === -64.8 && both.violations[0].short === 84.8 && h.page('reachWhyNo(8, 1, reachPair(8, 1))').includes('۸۴٫۸') && h.page('reachWhyNo(8, 1, reachPair(8, 1))').includes('حد پایین X برابر ۲۰'), h.page('reachWhyNo(8, 1, reachPair(8, 1))'));
}

// ============================== 3. the card: both ends of the bank, and who loses what ==============================
{
  const h = await fresh();
  const from = h.requests.length;
  h.page('setTabForTest = null');
  await h.page('reachShown()');
  const rq = reads(h, from);
  report('opening the card reads GET /api/calibration/get and GET /api/cycle/data, once each, and sends no POST', rq.length === 2 && rq.every(r => r.method === 'GET') && h.requests.slice(from).filter(r => r.method === 'POST' && r.path !== '/api/status').length === 0, rq.map(r => r.method + ' ' + r.path).join(', '));
  const m = h.page('(() => { const x = reachMatrix(); return { blocked: x.blocked, untaught: x.untaught, taught: x.taught.length, runs: x.runs.filter(r => r.no.length).map(r => [r.from, r.to, r.ok, r.no]) }; })()');
  const seq = (a, b) => Array.from({ length: b - a + 1 }, (_, i) => a + i);
  report('the two ends of each side cost different nozzles: nozzle 1 cannot reach feeders 34 to 40 and 74 to 80, nozzles 5 to 8 cannot reach 1 to 6 and 41 to 46 (6 to 8 also 10), nozzles 2 to 4 reach every taught feeder',
    JSON.stringify(m.blocked['1']) === JSON.stringify([...seq(34, 40), ...seq(74, 80)]) && JSON.stringify(m.blocked['5']) === JSON.stringify([...seq(1, 6), ...seq(41, 46)])
    && JSON.stringify(m.blocked['6']) === JSON.stringify([...seq(1, 6), 10, ...seq(41, 46)]) && JSON.stringify(m.blocked['7']) === JSON.stringify([...seq(1, 6), 10, ...seq(41, 46)])
    && JSON.stringify(m.blocked['8']) === JSON.stringify([...seq(1, 6), 10, ...seq(41, 46)])
    && m.blocked['2'].length === 0 && m.blocked['3'].length === 0 && m.blocked['4'].length === 0, JSON.stringify(m.blocked));
  report('... 78 feeders are taught (22 and 62 are not), and the runs of feeders with the same answer are 1 to 6, 10, 34 to 40, 41 to 46 and 74 to 80',
    m.taught === 78 && JSON.stringify(m.untaught) === JSON.stringify([22, 62]) && JSON.stringify(m.runs) === JSON.stringify([[1, 6, [1, 2, 3, 4], [5, 6, 7, 8]], [10, 10, [1, 2, 3, 4, 5], [6, 7, 8]], [34, 40, [2, 3, 4, 5, 6, 7, 8], [1]], [41, 46, [1, 2, 3, 4], [5, 6, 7, 8]], [74, 80, [2, 3, 4, 5, 6, 7, 8], [1]]]), JSON.stringify(m.runs));
  const out = h.text('reachOut');
  report('the status line says 78 feeders were checked and 27 lose a nozzle, lists the untaught ones (22 and 62), the unmeasured nozzles (3 to 8) and the feeder taught under another datum (2)',
    out.includes('۷۸ فیدر آموزش‌داده‌شده بررسی شد') && out.includes('۲۷ فیدر دست‌کم یک نازل را از دست می‌دهد') && out.includes('۲۲، ۶۲') && out.includes('اندازه‌گیری‌شده نیست') && out.includes('۳ تا ۸')
    && out.includes('۱ فیدر زیر دیتوم دیگری') && out.includes(': ۲.'), out);
  report('... in warning colour (unmeasured offsets and a stale datum), and with the rule written out', h.cls('reachOut').includes('tpv-warn') && out.includes('جای گانتری = (جای جیب − top_link) − آفست نازل'), h.cls('reachOut'));
  const nb = h.markup('reachNozzleBody');
  const rowOf = n => (nb.split('</tr>').find(r => r.includes(`<b>N${n} (`)) || '');
  const tx = r => textOf(r.replace(/<\/t[dh]>/g, ' | '));
  report('the nozzle table: nozzle 1 loses «۳۴ تا ۴۰، ۷۴ تا ۸۰» (20 mm short, X high, feeder 34); nozzle 8 loses «۱ تا ۶، ۱۰، ۴۱ تا ۴۶» (84.8 mm short, X low, feeder 1); nozzle 3 loses nothing',
    tx(rowOf(1)).includes('۳۴ تا ۴۰، ۷۴ تا ۸۰') && tx(rowOf(1)).includes('۲۰ میلی‌متر (X بالا، فیدر ۳۴)') && tx(rowOf(8)).includes('۱ تا ۶، ۱۰، ۴۱ تا ۴۶') && tx(rowOf(8)).includes('۸۴٫۸ میلی‌متر (X پایین، فیدر ۱)')
    && tx(rowOf(3)).includes('هیچ') && tx(rowOf(5)).includes('۱۶٫۷ میلی‌متر'), [tx(rowOf(1)), tx(rowOf(8)), tx(rowOf(3))].join(' // '));
  report('... offsets are shown with their source: nozzle 1 the reference (its own state, neither measured nor factory), nozzle 2 measured, the others factory',
    tx(rowOf(1)).includes('نازل مرجع X/Y') && !tx(rowOf(1)).includes('اندازه‌گیری‌شده') && !tx(rowOf(1)).includes('کارخانه') && tx(rowOf(2)).includes('۲۲٫۲۵ ، ۰') && tx(rowOf(2)).includes('اندازه‌گیری‌شده') && !tx(rowOf(2)).includes('نازل مرجع') && tx(rowOf(4)).includes('کارخانه') && !tx(rowOf(4)).includes('نازل مرجع'), [tx(rowOf(1)), tx(rowOf(2)), tx(rowOf(4))].join(' // '));
  const fb = textOf(h.markup('reachFeederBody').replace(/<\/t[dh]>/g, ' | '));
  report('the feeder table has exactly the five runs, each with who reaches and who does not (F۱ تا F۶: N۱ تا N۴ / N۵ تا N۸; F۱۰; F۳۴ تا F۴۰: N۱ loses; F۴۱ تا F۴۶: N۵ تا N۸ lose; F۷۴ تا F۸۰: N۱ loses)',
    (h.markup('reachFeederBody').match(/<tr>/g) || []).length === 5 && fb.includes('F۱ تا F۶') && fb.includes('N۱ تا N۴') && fb.includes('N۵ تا N۸') && fb.includes('F۱۰') && fb.includes('N۶ تا N۸') && fb.includes('F۳۴ تا F۴۰') && fb.includes('F۴۱ تا F۴۶') && fb.includes('F۷۴ تا F۸۰') && fb.includes('N۲ تا N۸'), fb);
  report('the read time is shown', h.text('reachAt').startsWith('آخرین خواندن از سرور:'), h.text('reachAt'));
}

// ============================== 4. the placement table: marks, and the lists ==============================
{
  const h = await fresh();
  await h.page('reachEnsure(true)');
  setComps(h, [comp('R1', 3, 6), comp('R2', 3, 2), comp('R3', 76, 1), comp('R4', 20, 8), comp('R5', 3, null), comp('R6', 3, 7, { skip: true })]);
  const t = h.markup('pnpTableBody');
  const rows = t.split('</tr>');
  const row = ref => rows.find(r => r.includes(`<b>${ref}</b>`)) || '';
  report('a component whose nozzle cannot reach its feeder carries «⛔ نمی‌رسد» with the reason in its title (R1: N6 on F3; R3: N1 on F76); a reachable one carries none (R2, R4)',
    row('R1').includes('⛔ نمی‌رسد') && row('R1').includes('title="برای اینکه نوک نازل ۶ روی جیب فیدر ۳ بیفتد') && row('R3').includes('⛔ نمی‌رسد') && !row('R2').includes('⛔ نمی‌رسد</span>') && !row('R4').includes('⛔ نمی‌رسد</span>'));
  report('... a component with no nozzle carries no mark', !row('R5').includes('tpv-bad') && !row('R5').includes('tpv-warn'));
  const sum = h.text('jobSummary');
  report('the job summary counts the unreachable pairs of the components that will be placed (R1, R3; the skipped R6 does not count)', sum.includes('⛔ 2 قطعه نازلی دارد که به فیدرش نمی‌رسد'), sum);
  const noz3 = h.page('nozzleOptions(null, 3)');
  const opt = (s, v) => (new RegExp(`<option value="${v}"[^>]*>[^<]*</option>`).exec(s) || [''])[0];
  report('the nozzle list for feeder 3 disables and marks nozzles 5 to 8 and leaves 1 to 4 alone',
    [5, 6, 7, 8].every(n => /\sdisabled/.test(opt(noz3, n)) && opt(noz3, n).includes('⛔ نمی‌رسد')) && [1, 2, 3, 4].every(n => !/disabled/.test(opt(noz3, n)) && !opt(noz3, n).includes('⛔')), noz3);
  report('... the nozzle already chosen stays selectable and keeps its mark (nozzleOptions(6, 3)), so the table never hides a bad pair', /<option value="6" selected>/.test(h.page('nozzleOptions(6, 3)')) && !/<option value="6"[^>]*disabled/.test(h.page('nozzleOptions(6, 3)')) && h.page('nozzleOptions(6, 3)').includes('N6 (F) ⛔'));
  const fd6 = h.page('feederOptions(null, 6)');
  const fd1 = h.page('feederOptions(null, 1)');
  report('the feeder list for nozzle 6 disables feeders 1 to 6, 10 and 41 to 46 (and 34 to 40 and 74 to 80 stay open for it), the list for nozzle 1 disables 34 to 40 and 74 to 80 and neither 1 nor 41',
    [1, 2, 6, 10, 41, 43, 46].every(f => /\sdisabled/.test(opt(fd6, f))) && ![7, 9, 11, 34, 40, 47, 74, 80].some(f => /disabled/.test(opt(fd6, f)))
    && [34, 37, 40, 74, 80].every(f => /\sdisabled/.test(opt(fd1, f))) && ![1, 6, 33, 41, 73].some(f => /disabled/.test(opt(fd1, f))));
  report('no nozzle given -> no feeder disabled; no feeder given -> no nozzle disabled', !/disabled/.test(h.page('feederOptions(null)')) && !/disabled/.test(h.page('nozzleOptions(null)')) && !/disabled/.test(h.page('nozzleOptions(null, null)')));
  report('no error across the table drawing', h.errors.length === 0, h.errors.map(e => String(e && e.message)).join(' | '));
}

// ============================== 5. the refusal, as a whole ==============================
{
  const h = await fresh();
  await h.page('reachEnsure(true)');
  setComps(h, [comp('R1', 3, null), comp('R2', 20, 6)]);
  h.page("document.getElementById('groupAssign').checked = false");
  let k = h.requests.length;
  await h.page("assignFeederNozzle(0, 'nozzle', '6')");
  report('choosing nozzle 6 for a part on feeder 3 is refused: nothing is changed, and the answer is a fresh read first and no POST',
    JSON.stringify(pairs(h)) === JSON.stringify([[3, null], [20, 6]]) && reads(h, k).length === 2 && h.requests.slice(k).filter(r => r.method === 'POST' && r.path !== '/api/status').length === 0, JSON.stringify(pairs(h)) + ' ' + reads(h, k).length);
  const toast = h.text('refusalToast'), log = h.text('jobLogBox');
  report('... the refusal says which nozzle and feeder, why (G, the limit and the shortfall in mm), which nozzles do reach feeder 3 (1 to 4), and that nothing changed; it is on the toast and in the job log',
    toast.includes('نازل ۶ به فیدر ۳ نمی‌رسد') && toast.includes('حد پایین X برابر ۲۰') && toast.includes('نازل‌هایی که به فیدر ۳ می‌رسند: ۱ تا ۴') && toast.includes('هیچ تغییری اعمال نشد') && log.includes('نازل ۶ به فیدر ۳ نمی‌رسد'), toast);
  report('... and the table is drawn again with the choice it had (the part on feeder 3 has no nozzle)', h.markup('pnpTableBody').includes('<b>R1</b>') && !/<option value="6" selected>/.test(h.markup('pnpTableBody').split('</tr>')[0]));
  k = h.requests.length;
  await h.page("assignFeederNozzle(0, 'nozzle', '3')");
  report('choosing nozzle 3 for it is accepted (it reaches feeder 3)', JSON.stringify(pairs(h)) === JSON.stringify([[3, 3], [20, 6]]), JSON.stringify(pairs(h)));
  // the other half: a feeder for a part that already has a nozzle
  await h.page("assignFeederNozzle(1, 'feeder', '4')");
  report('choosing feeder 4 for the part with nozzle 6 is refused too (the feeder side of the same pair), with the feeders nozzle 6 cannot reach named (1 to 6, 10 and 41 to 46)',
    JSON.stringify(pairs(h)[1]) === JSON.stringify([20, 6]) && h.text('refusalToast').includes('نازل ۶ به فیدر ۴ نمی‌رسد') && h.text('refusalToast').includes('فیدرهایی که نازل ۶ به آنها نمی‌رسد: ۱ تا ۶، ۱۰، ۴۱ تا ۴۶'), h.text('refusalToast'));
  await h.page("assignFeederNozzle(1, 'feeder', '30')");
  report('choosing feeder 30 for it is accepted', JSON.stringify(pairs(h)[1]) === JSON.stringify([30, 6]), JSON.stringify(pairs(h)));
  // clearing is never refused
  setComps(h, [comp('R1', 3, 6)]);
  k = h.requests.length;
  await h.page("assignFeederNozzle(0, 'nozzle', '')");
  await h.page("assignFeederNozzle(0, 'feeder', '')");
  report('clearing a choice is always accepted and reads nothing (the part on F3 with N6 loses both)', JSON.stringify(pairs(h)) === JSON.stringify([[null, null]]) && reads(h, k).length === 0, JSON.stringify(pairs(h)) + ' ' + reads(h, k).length);
  // a feeder nobody can reach
  const f = feedersOf(); f['13'] = rec(300, 25);
  h.view = viewOf(f);
  setComps(h, [comp('R1', 13, null)]);
  await h.page("assignFeederNozzle(0, 'nozzle', '2')");
  report('a feeder no nozzle reaches (feeder 13 is 15 mm short on Y) refuses every nozzle and says so, picking none to suggest',
    JSON.stringify(pairs(h)) === JSON.stringify([[13, null]]) && h.text('refusalToast').includes('هیچ نازلی به فیدر ۱۳ نمی‌رسد') && h.text('refusalToast').includes('حد پایین Y برابر ۲۰'), h.text('refusalToast'));
}

// --- 6. the group box: the whole group or nothing ---
{
  const h = await fresh();
  await h.page('reachEnsure(true)');
  h.page("document.getElementById('groupAssign').checked = true");
  setComps(h, [comp('A1', 3, null), comp('A2', 80, null), comp('A3', 20, null, { val: '10k' })]);
  await h.page("assignFeederNozzle(0, 'nozzle', '1')");
  report('with the group box ticked, nozzle 1 for the part on feeder 3 would also go to the part on feeder 80 (which nozzle 1 cannot reach): the whole assignment is refused, no part changes',
    JSON.stringify(pairs(h)) === JSON.stringify([[3, null], [80, null], [20, null]]) && h.text('refusalToast').includes('نازل ۱ به فیدر ۸۰ نمی‌رسد'), JSON.stringify(pairs(h)) + h.text('refusalToast'));
  await h.page("assignFeederNozzle(0, 'nozzle', '2')");
  report('nozzle 2 reaches both feeders: it goes to both parts of the group and not to the part of another value', JSON.stringify(pairs(h)) === JSON.stringify([[3, 2], [80, 2], [20, null]]), JSON.stringify(pairs(h)));
  setComps(h, [comp('A1', 3, null), comp('A2', 76, null)]);
  await h.page("assignFeederNozzle(0, 'nozzle', '1')");
  report('a group whose second part sits on a feeder nozzle 1 cannot reach (feeder 76) is refused although the first part would be fine: neither part changes, and the sentence names feeder 76', JSON.stringify(pairs(h)) === JSON.stringify([[3, null], [76, null]]) && h.text('refusalToast').includes('نازل ۱ به فیدر ۷۶ نمی‌رسد'), h.text('refusalToast'));
  setComps(h, [comp('A1', 1, null), comp('A2', 2, null)]);
  await h.page("assignFeederNozzle(0, 'nozzle', '7')");
  report('two parts of the group are both unreachable: the sentence counts the other one («۱ قطعهٔ دیگر از همین گروه»)', h.text('refusalToast').includes('۱ قطعهٔ دیگر از همین گروه') && JSON.stringify(pairs(h)) === JSON.stringify([[1, null], [2, null]]), h.text('refusalToast'));
}

// --- 7. what the numbers cannot judge is shown and not refused ---
{
  for (const [name, mk, want] of [
    ['no top_link', () => calOf({ top_link: undefined }), 'top_link'],
    ['a calibration still in the old frame', () => calOf({ offset_frame: 'top_camera_legacy' }), 'قاب قدیمی'],
  ]) {
    const h = await fresh({ cal: mk() });
    await h.page('reachEnsure(true)');
    setComps(h, [comp('R1', 3, null)]);
    h.page("document.getElementById('groupAssign').checked = false");
    await h.page("assignFeederNozzle(0, 'nozzle', '6')");
    report(`${name}: the pair is 'unknown', the assignment goes through, the row carries «؟», and the card says it cannot work it out (${want})`,
      h.page('reachPair(6, 3).state') === 'unknown' && JSON.stringify(pairs(h)) === JSON.stringify([[3, 6]]) && h.markup('pnpTableBody').includes('class="tpv-warn"') && !h.markup('pnpTableBody').includes('⛔ نمی‌رسد</span>')
      && h.text('reachOut').includes('حساب نمی‌شود') && h.text('reachOut').includes(want) && h.errors.length === 0, h.text('reachOut'));
    // Only what the owner declared is in the table then: nozzle 8 and nozzle 1 lose their declared feeders (said so), every other nozzle is «نامعلوم», and there is no feeder table.
    const nbm = h.markup('reachNozzleBody');
    const rowN = n => textOf(nbm.split('</tr>').find(r => r.includes(`<b>N${n} (`)) || '');
    report(`${name}: the nozzle table lists only the declared feeders (N8: ۱ تا ۶، ۴۱ تا ۴۶, N1: ۳۴ تا ۴۰، ۷۴ تا ۸۰, each marked «اعلام‌شده»), says «نامعلوم» for every other nozzle (never «هیچ»), and the feeder table is empty`,
      rowN(8).includes('۱ تا ۶، ۴۱ تا ۴۶ (اعلام‌شده)') && rowN(1).includes('۳۴ تا ۴۰، ۷۴ تا ۸۰ (اعلام‌شده)') && [2, 3, 4, 5, 6, 7].every(n => rowN(n).includes('نامعلوم')) && !nbm.includes('هیچ') && h.markup('reachFeederBody') === '', rowN(8) + ' // ' + rowN(3));
    report(`${name}: the declared pairs are refused all the same (nozzle 8 on feeders 3 and 44, nozzle 1 on feeders 76 and 36, one on each side), with 'geometry' unknown, while an undeclared pair is not`,
      [[8, 3], [8, 44], [1, 76], [1, 36]].every(([n, f]) => h.page(`reachPair(${n}, ${f}).state`) === 'no' && h.page(`reachPair(${n}, ${f}).geometry`) === 'unknown')
      && [[7, 3], [7, 44], [2, 76], [2, 36]].every(([n, f]) => h.page(`reachPair(${n}, ${f}).state`) === 'unknown'));
  }
  const noOff = calOf(); delete noOff.nozzles['6'];
  let h = await fresh({ cal: noOff });
  await h.page('reachEnsure(true)');
  report('a nozzle without an offset is unknown (and the others are judged): nozzle 6 unknown, nozzle 5 on feeder 3 refused', h.page('reachPair(6, 3).state') === 'unknown' && h.page('reachPair(5, 3).state') === 'no' && h.page('reachPair(6, 3).why').includes('آفست نازل ۶'));
  h = await fresh();
  await h.page('reachEnsure(true)');
  report('a feeder not taught is unknown for every nozzle (feeders 22 and 62)', [22, 62].every(f => [1, 4, 8].every(n => h.page(`reachPair(${n}, ${f}).state`) === 'unknown')) && h.page('reachPair(1, 22).why').includes('آموزش داده نشده'));
  h.page('machineState.limits = undefined');
  report('limits the status did not carry make every pair unknown, never reachable', h.page('reachPair(1, 3).state') === 'unknown' && h.page('reachPair(1, 3).why').includes('حدهای نرم'));
  h.page("machineState.limits = { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20 }");
  report('... and so does one missing limit out of four', h.page('reachPair(1, 3).state') === 'unknown');
  h = await fresh();
  report('before any read an undeclared pair is neither marked nor refused (R1: nozzle 6 on feeder 3 carries no «؟» and no «⛔ نمی‌رسد»), and the card asks for the read',
    (() => { setComps(h, [comp('R1', 3, 6)]); h.page('reachRender()'); return !h.markup('pnpTableBody').includes('tpv-warn') && !h.markup('pnpTableBody').includes('⛔ نمی‌رسد</span>') && h.text('reachOut').includes('هنوز از سرور خوانده نشده'); })());
  report('... but a declared pair is already refused then (R2: nozzle 8 on feeder 3 carries «⛔ نمی‌رسد» with the owner\'s declaration in its title)',
    (() => { setComps(h, [comp('R1', 3, 6), comp('R2', 3, 8)]); const rows = h.markup('pnpTableBody').split('</tr>'); const row = ref => rows.find(r => r.includes(`<b>${ref}</b>`)) || ''; return !row('R1').includes('⛔ نمی‌رسد</span>') && row('R2').includes('⛔ نمی‌رسد</span>') && row('R2').includes('اعلام کرده است'); })());
}

// --- 7b. what the owner declared: refused whatever the arithmetic says, and the card compares ---
{
  const decl = h => h.page('REACH_DECLARED.map(d => [d.nozzle, d.from, d.to, d.by, d.on, d.side])');
  const h0 = await fresh();
  report('the declared physical facts are exactly four, two on each side of the machine: nozzle 8 cannot reach feeders 1 to 6 and 41 to 46, nozzle 1 cannot reach feeders 34 to 40 and 74 to 80, all dated 2026-10-28 and attributed to the owner; the list is frozen',
    JSON.stringify(decl(h0)) === JSON.stringify([[8, 1, 6, 'صاحب دستگاه', '2026-10-28', 'min'], [8, 41, 46, 'صاحب دستگاه', '2026-10-28', 'min'], [1, 34, 40, 'صاحب دستگاه', '2026-10-28', 'max'], [1, 74, 80, 'صاحب دستگاه', '2026-10-28', 'max']]) && h0.page('Object.isFrozen(REACH_DECLARED) && REACH_DECLARED.every(d => Object.isFrozen(d))') === true, JSON.stringify(decl(h0)));
  const dd = (n, f) => h0.page(`reachDeclared(${n}, ${f}) !== null`);
  report('reachDeclared is exact on its edges, on both sides: nozzle 8 on feeders 1, 6, 41 and 46 yes, 0, 7, 40 and 47 no; nozzle 1 on 34, 40, 74 and 80 yes, 33, 41, 73 and 81 no; other nozzles and the other end of each side no; a non-integer is never declared',
    dd(8, 1) && dd(8, 6) && dd(8, 41) && dd(8, 46) && !dd(8, 0) && !dd(8, 7) && !dd(8, 40) && !dd(8, 47)
    && dd(1, 34) && dd(1, 40) && dd(1, 74) && dd(1, 80) && !dd(1, 33) && !dd(1, 41) && !dd(1, 73) && !dd(1, 81)
    && !dd(7, 3) && !dd(7, 44) && !dd(2, 76) && !dd(2, 36) && !dd(8, 76) && !dd(8, 36) && !dd(1, 3) && !dd(1, 43)
    && h0.page('reachDeclared(8.5, 3)') === null && h0.page("reachDeclared('8', 3)") === null && h0.page('reachDeclared(8, NaN)') === null && h0.page('reachDeclared(null, undefined)') === null);

  // The Rust planner holds the same four declarations as the page: two of the three lists (the server's is read below).
  {
    const rs = readFileSync(join(here, '..', 'smt-planner', 'src', 'reach.rs'), 'utf8');
    const at = rs.indexOf('pub fn owner_2026_10_28');
    const body = rs.slice(at, rs.indexOf('/// What the arithmetic alone says about a declared pair.'));
    const found = [...body.matchAll(/head:\s*HeadId\((\d+)\),\s*first_feeder:\s*(\d+),\s*last_feeder:\s*(\d+),\s*side:\s*Side::(Low|High)/g)].map(m => [Number(m[1]), Number(m[2]), Number(m[3]), m[4] === 'Low' ? 'min' : 'max']);
    const page = decl(h0).map(d => [d[0], d[1], d[2], d[5]]);
    report('the Rust planner (DeclaredReach::owner_2026_10_28) and the page (REACH_DECLARED) hold the same pairs, ranges and ends of travel: ' + JSON.stringify(page),
      at > 0 && JSON.stringify(found) === JSON.stringify(page) && body.includes('"2026-10-28"') && decl(h0).every(d => d[4] === '2026-10-28'), JSON.stringify(found));
  }

  // The server (webui-server.ps1: Get-DeclaredReach) holds the same four declarations: one list in three places. Its run check
  // (cycle.ps1, nozzle_cannot_reach_feeder) is handed the list in the facts (Get-RunPlanFacts reads it from Get-DeclaredReach) and its
  // nozzle-to-feeder move (Invoke-NozzleGoFeeder) asks it through Find-DeclaredReach.
  {
    const srv = readFileSync(join(here, '..', 'webui-server.ps1'), 'utf8');
    const cyc = readFileSync(join(here, '..', 'cycle.ps1'), 'utf8');
    const at = srv.indexOf('function Get-DeclaredReach');
    const body = srv.slice(at, srv.indexOf('# The declaration that covers nozzle', at));
    const found = [...body.matchAll(/@\{\s*nozzle\s*=\s*(\d+);\s*first\s*=\s*(\d+);\s*last\s*=\s*(\d+);\s*side\s*=\s*'(min|max)';\s*by\s*=\s*'the owner';\s*on\s*=\s*'(\d{4}-\d{2}-\d{2})'\s*\}/g)].map(m => [Number(m[1]), Number(m[2]), Number(m[3]), m[4], m[5]]);
    const page = decl(h0).map(d => [d[0], d[1], d[2], d[5], d[4]]);
    report('the server (Get-DeclaredReach in webui-server.ps1) and the page (REACH_DECLARED) hold the same pairs, ranges, ends of travel and date, in the same order: ' + JSON.stringify(page),
      at > 0 && found.length === 4 && JSON.stringify(found) === JSON.stringify(page), JSON.stringify(found));
    const entries = (body.match(/@\{\s*nozzle\s*=/g) || []).length;
    report('... and the server\'s list has no entry that this reading missed (4 entries in the function, 4 read)', entries === 4);
    const go = srv.slice(srv.indexOf('function Invoke-NozzleGoFeeder'), srv.indexOf('function Invoke-BoardTouch'));
    report('the server\'s nozzle-to-feeder move asks Find-DeclaredReach before it reads the feeders file, and refuses with nozzle_cannot_reach_feeder',
      /Find-DeclaredReach/.test(go) && go.indexOf('Find-DeclaredReach') < go.indexOf('Get-FeedersFileState') && /"nozzle_cannot_reach_feeder"/.test(go));
    report('the server\'s run check (cycle.ps1) judges against the list in its facts and raises nozzle_cannot_reach_feeder, once per feeder and nozzle',
      /\$declared = Find-RunDeclaredReach \$declaredReach \$n \$fd/.test(cyc) && /Add-RunPlanProblem \$rep 'nozzle_cannot_reach_feeder' \(\[string\]\$fd \+ "\|" \+ \[string\]\$n\)/.test(cyc));
    report('... the list is read once, from the facts, and a check handed none stops with an exception rather than passing every pair',
      /\$declaredReach = \$facts\['declared_reach'\]/.test(cyc) && /if \(\$null -eq \$declaredReach\) \{ throw /.test(cyc) && !/Find-DeclaredReach/.test(cyc.slice(cyc.indexOf('function Test-RunPlanAgainst'))));
    const facts = cyc.slice(cyc.indexOf('function Get-RunPlanFacts'), cyc.indexOf('function Find-RunDeclaredReach'));
    report('... and the facts the server builds carry the list from Get-DeclaredReach', /\$f\.declared_reach = @\(Get-DeclaredReach\)/.test(facts));
  }

  // The two sides are declared alike: 41 faces 1 and 80 faces 40, so both run the same way along X and the same limits hold on each (owner,
  // 2026-10-28). Every declaration on the first side (1 to 40) has its twin 40 feeders on, for the same nozzle and the same end of travel, and no
  // range straddles the two sides.
  {
    const d = decl(h0).map(x => ({ nozzle: x[0], from: x[1], to: x[2], side: x[5] }));
    const first = d.filter(x => x.to <= 40), second = d.filter(x => x.from >= 41);
    const twin = (a, b) => a.nozzle === b.nozzle && a.side === b.side && b.from === a.from + 40 && b.to === a.to + 40;
    report('the two sides of the machine are declared alike: no range straddles feeders 40 and 41, every first-side declaration has its twin 40 feeders on, and nothing on the second side stands alone',
      first.length === 2 && first.length + second.length === d.length && first.every(a => second.some(b => twin(a, b))) && second.every(b => first.some(a => twin(a, b))), JSON.stringify(d));
  }

  // a. before any read, and with nothing readable at all: refused, and said so
  {
    const h = await fresh({ cal: { throws: true }, view: { throws: true } });
    const p = h.page('reachPair(8, 3)');
    report('with nothing read the declared pair is already «no» (declaration, geometry unknown, no violations, no shortfall), and its sentence names the declaration and says the arithmetic cannot judge yet',
      p.state === 'no' && p.geometry === 'unknown' && p.violations.length === 0 && p.maxShort === 0 && h.page('reachWhyNo(8, 3, reachPair(8, 3))').includes('اعلام کرده است') && h.page('reachWhyNo(8, 3, reachPair(8, 3))').includes('هنوز نمی‌تواند نظر بدهد'), h.page('reachWhyNo(8, 3, reachPair(8, 3))'));
    report('... the lists disable it before any read: nozzle 8 is disabled for feeder 3 (and still selectable if already chosen), feeder 3 is disabled for nozzle 8, an undeclared option is left open',
      /\sdisabled/.test((new RegExp('<option value="8"[^>]*>[^<]*</option>').exec(h.page('nozzleOptions(null, 3)')) || [''])[0]) && !/disabled/.test((new RegExp('<option value="7"[^>]*>[^<]*</option>').exec(h.page('nozzleOptions(null, 3)')) || [''])[0])
      && !/<option value="8"[^>]*disabled/.test(h.page('nozzleOptions(8, 3)')) && /\sdisabled/.test((new RegExp('<option value="3"[^>]*>[^<]*</option>').exec(h.page('feederOptions(null, 8)')) || [''])[0]));
    setComps(h, [comp('R1', 3, null), comp('R2', 76, null)]);
    h.page("document.getElementById('groupAssign').checked = false");
    await h.page("assignFeederNozzle(0, 'nozzle', '8')");
    report('choosing nozzle 8 for a part on feeder 3 is refused even though nothing could be read (the arithmetic cannot speak, the declaration does): the part is unchanged and the sentence names the declaration and the feeders nozzle 8 loses',
      JSON.stringify(pairs(h)) === JSON.stringify([[3, null], [76, null]]) && h.text('refusalToast').includes('نازل ۸ به فیدر ۳ نمی‌رسد') && h.text('refusalToast').includes('اعلام کرده است') && h.text('refusalToast').includes('هیچ تغییری اعمال نشد'), h.text('refusalToast'));
    await h.page("assignFeederNozzle(1, 'nozzle', '1')");
    report('... and so is nozzle 1 for a part on feeder 76; nozzle 2 for it is accepted (nothing declared, nothing known)',
      JSON.stringify(pairs(h)) === JSON.stringify([[3, null], [76, null]]) && h.text('refusalToast').includes('نازل ۱ به فیدر ۷۶ نمی‌رسد'), h.text('refusalToast'));
    await h.page("assignFeederNozzle(1, 'nozzle', '2')");
    report('... nozzle 2 for the part on feeder 76 goes through', JSON.stringify(pairs(h)) === JSON.stringify([[3, null], [76, 2]]), JSON.stringify(pairs(h)));
    setComps(h, []);
    const fill = (ref, fd, nz) => { const set = (id, v) => { h.el(id).value = v; }; set('mRef', ref); set('mX', '10'); set('mY', '20'); set('mVal', '1k'); set('mPkg', '0402'); set('mRot', '0'); set('mSide', 'top'); set('mFeeder', fd); set('mNozzle', nz); };
    fill('M1', '5', '8');
    await h.page('addManualComponent(false)');
    report('the manual form refuses nozzle 8 on feeder 5 although nothing could be read, and the part is not added', h.page('components.length') === 0 && h.alerts.length === 1 && h.alerts[0].includes('نازل ۸ به فیدر ۵ نمی‌رسد') && h.alerts[0].includes('قطعه اضافه نشد'), h.alerts.join(' | '));
    report('no error anywhere on this path', h.errors.length === 0, h.errors.map(e => String(e && e.message)).join(' | '));
  }

  // b. the arithmetic agrees (the default world): the declaration and the geometry say the same, and the card says so
  {
    const h = await fresh();
    await h.page('reachEnsure(true)');
    const p = h.page('reachPair(8, 3)');
    report('when the geometry agrees (the default world: nozzle 8 over feeder 3 needs G -64.8) the verdict carries both: state no, declared, geometry no, the shortfall of the arithmetic',
      p.state === 'no' && p.geometry === 'no' && p.violations.length === 1 && p.maxShort > 0 && p.declared.nozzle === 8, JSON.stringify(p));
    const why = h.page('reachWhyNo(8, 3, reachPair(8, 3))');
    report('... its sentence names the declaration, says the arithmetic says the same and then gives the arithmetic\'s own reason (the limit and the shortfall)', why.includes('اعلام کرده است') && why.includes('حساب هندسه هم همین را می‌گوید') && why.includes('حد پایین X برابر ۲۰'), why);
    const out = h.text('reachOut');
    report('the card says for each declared pair that the arithmetic agrees with all of it, and does not turn amber for that (no unmeasured offsets here would add warn, so only the lines are checked)',
      out.includes('نازل ۸ از نظر فیزیکی به فیدرهای ۱ تا ۶ نمی‌رسد') && out.includes('نازل ۸ از نظر فیزیکی به فیدرهای ۴۱ تا ۴۶ نمی‌رسد') && out.includes('نازل ۱ از نظر فیزیکی به فیدرهای ۳۴ تا ۴۰ نمی‌رسد') && out.includes('نازل ۱ از نظر فیزیکی به فیدرهای ۷۴ تا ۸۰ نمی‌رسد')
      && (out.match(/حساب هندسه با همهٔ آنها موافق است/g) || []).length === 4 && !out.includes('⚠ حساب هندسه می‌گوید'), out);
    report('the geometry\'s extra refusals (the nozzles in between, and feeder 10 for nozzle 8) are listed apart from the declared ones: nozzle 5 «۱ تا ۶، ۴۱ تا ۴۶», nozzle 8 «۱۰» only, nozzle 1 not at all',
      out.includes('حساب هندسه جدا از اعلام صاحب دستگاه این فیدرها را هم رد می‌کند') && out.includes('نازل ۵: ۱ تا ۶، ۴۱ تا ۴۶') && out.includes('نازل ۸: ۱۰') && !/نازل ۱: /.test(out.split('\n').find(l => l.includes('جدا از اعلام')) || ''), out);
  }

  // c. the arithmetic disagrees: the declaration wins, and the card says what to check
  {
    const f = feedersOf();
    for (let i = 1; i <= 6; i++) { f[String(i)] = rec(300, 200); f[String(40 + i)] = rec(300, 200); }   // by the numbers nozzle 8 reaches these, on both sides (G = 135.2)
    f['10'] = rec(300, 200);   // and feeder 10, which the default world takes from it, so that nozzle 8 loses nothing but the declared feeders
    const h = await fresh({ view: viewOf(f) });
    await h.page('reachEnsure(true)');
    const p = h.page('reachPair(8, 3)');
    report('when the geometry says the nozzle reaches (feeders 1 to 6 and 41 to 46 taught at x 300, nozzle 8 needs G 135.2), the declared pair is still «no»: geometry ok, no violation, no shortfall',
      p.state === 'no' && p.geometry === 'ok' && p.violations.length === 0 && p.maxShort === 0 && h.page("reachGeometry(8, 3).state") === 'ok', JSON.stringify(p));
    const why = h.page('reachWhyNo(8, 3, reachPair(8, 3))');
    report('... its sentence says the arithmetic says the opposite and that the declaration takes precedence', why.includes('اعلام کرده است') && why.includes('خلاف این را می‌گوید') && why.includes('اعلام صاحب دستگاه مقدم است'), why);
    const out = h.text('reachOut');
    report('... the card says so with a ⚠ naming what can be wrong (top_link, the offset of nozzle 8, the soft limits, the pockets) and goes amber',
      out.includes('⚠ حساب هندسه می‌گوید نازل ۸ به فیدرهای ۱ تا ۶ می‌رسد') && out.includes('⚠ حساب هندسه می‌گوید نازل ۸ به فیدرهای ۴۱ تا ۴۶ می‌رسد') && out.includes('top_link') && out.includes('آفست نازل ۸') && out.includes('حدهای نرم') && h.cls('reachOut').includes('tpv-warn'), out);
    report('... the declared pairs of nozzle 1 (34 to 40 and 74 to 80) still agree and are reported as such', (out.match(/حساب هندسه با همهٔ آنها موافق است/g) || []).length === 2, out);
    setComps(h, [comp('R1', 3, 8), comp('R2', 3, 7), comp('R3', 3, null)]);
    const rows = h.markup('pnpTableBody').split('</tr>');
    const row = ref => rows.find(r => r.includes(`<b>${ref}</b>`)) || '';
    report('the row of the declared pair is marked «⛔ نمی‌رسد» although the geometry reaches (R1: N8 on F3); the neighbour N7 on F3 is not (R2)', row('R1').includes('⛔ نمی‌رسد</span>') && !row('R2').includes('⛔ نمی‌رسد</span>'));
    report('the job summary counts it (⛔ 1 قطعه)', h.text('jobSummary').includes('⛔ 1 قطعه نازلی دارد که به فیدرش نمی‌رسد'), h.text('jobSummary'));
    h.page("document.getElementById('groupAssign').checked = false");
    await h.page("assignFeederNozzle(2, 'nozzle', '8')");
    report('choosing nozzle 8 for a part on feeder 3 is refused although the geometry reaches: nothing changes and the sentence carries the declaration',
      JSON.stringify(pairs(h)) === JSON.stringify([[3, 8], [3, 7], [3, null]]) && h.text('refusalToast').includes('اعلام کرده است') && h.text('refusalToast').includes('هیچ تغییری اعمال نشد'), h.text('refusalToast'));
    report('the nozzle table shows it too: nozzle 8 loses «۱ تا ۶» with no shortfall («—»)', (() => { const r = textOf((h.markup('reachNozzleBody').split('</tr>').find(x => x.includes('<b>N8 (')) || '').replace(/<\/t[dh]>/g, ' | ')); return r.includes('۱ تا ۶') && /—\s*\|\s*$/.test(r); })());
    const n = h.page('reachUnreachableCount()');
    report('reachUnreachableCount counts the declared pairs (1 here)', n === 1, String(n));
  }

  // d. mixed: the geometry agrees with part of the declaration only
  {
    const f = feedersOf();
    for (let i = 4; i <= 6; i++) f[String(i)] = rec(300, 200);   // feeders 1 to 3 stay at x 100 (agree), 4 to 6 reach by the numbers
    const h = await fresh({ view: viewOf(f) });
    await h.page('reachEnsure(true)');
    const out = h.text('reachOut');
    report('a declaration the geometry agrees with in part says which feeders agree and which do not: «با فیدرهای ۱ تا ۳ موافق است» and «نازل ۸ به فیدرهای ۴ تا ۶ می‌رسد»',
      out.includes('حساب هندسه با فیدرهای ۱ تا ۳ موافق است') && out.includes('⚠ حساب هندسه می‌گوید نازل ۸ به فیدرهای ۴ تا ۶ می‌رسد'), out);
  }

  // e. a declared feeder whose pocket is not taught: refused, listed, and the geometry «نامعلوم» for it
  {
    const f = feedersOf();
    delete f['80']; delete f['5']; delete f['36']; delete f['44'];
    const h = await fresh({ view: viewOf(f) });
    await h.page('reachEnsure(true)');
    const m = h.page('(() => { const x = reachMatrix(); return { b1: x.blocked["1"], b8: x.blocked["8"], untaught: x.untaught }; })()');
    report('an untaught pocket on a declared feeder is still refused and still listed as lost, on both sides (nozzle 1 loses 80 and 36, nozzle 8 loses 5 and 44), and the untaught list has them',
      m.b1.includes(80) && m.b1.includes(36) && m.b8.includes(5) && m.b8.includes(44) && JSON.stringify(m.untaught) === JSON.stringify([5, 22, 36, 44, 62, 80]) && h.page('reachPair(8, 5).state') === 'no' && h.page('reachPair(8, 5).geometry') === 'unknown'
      && h.page('reachPair(8, 44).state') === 'no' && h.page('reachPair(8, 44).geometry') === 'unknown' && h.page('reachPair(1, 36).state') === 'no' && h.page('reachPair(1, 36).geometry') === 'unknown', JSON.stringify(m));
    const out = h.text('reachOut');
    report('... the card says the geometry cannot tell for feeders 5 and 44 (nozzle 8) and 36 and 80 (nozzle 1), and that the pocket is not taught',
      ['۵', '۴۴', '۳۶', '۸۰'].every(n => out.includes(`برای فیدرهای ${n} حساب هندسه هنوز چیزی نمی‌تواند بگوید`)) && out.includes('آموزش داده نشده'), out);
  }

  // e2. "the arithmetic agrees" means it falls off the very end of the X travel the declaration describes, nothing else
  {
    const f = feedersOf();
    f['3'] = rec(300, 530);    // nozzle 8: X fine (G 132.7), Y over the high limit: refused, but not at the end the declaration describes
    f['4'] = rec(900, 200);    // nozzle 8: G 732.7, past the HIGH end of X (the end nozzle 1 loses, not nozzle 8)
    f['76'] = rec(20, 200);    // nozzle 1: G 7.5, past the LOW end (the end nozzle 8 loses, not nozzle 1)
    f['43'] = rec(300, 530);   // the same three on the other side of the machine (nozzle 8: Y over the limit; past the high end)
    f['44'] = rec(900, 200);
    f['36'] = rec(20, 200);    // nozzle 1 on the first side: past the low end
    const h = await fresh({ view: viewOf(f) });
    await h.page('reachEnsure(true)');
    const g = (n, ff) => h.page(`reachPair(${n}, ${ff}).geometry`);
    report('... the same on the other side of the machine: nozzle 8 on feeder 43 (Y over the limit) and 44 (past the high end of X), nozzle 1 on feeder 36 (past the low end) are «other»; nozzle 8 on 45 and 41, nozzle 1 on 35 and 40 (pockets at the declared end) stay «no»',
      g(8, 43) === 'other' && g(8, 44) === 'other' && g(1, 36) === 'other' && g(8, 45) === 'no' && g(8, 41) === 'no' && g(1, 35) === 'no' && g(1, 40) === 'no', [g(8, 43), g(8, 44), g(1, 36), g(8, 45), g(8, 41), g(1, 35), g(1, 40)].join());
    report('a declared pair the arithmetic refuses for another reason is «other», not agreement: nozzle 8 on feeder 3 (Y over the limit), on feeder 4 (past the high end of X), nozzle 1 on feeder 76 (past the low end); an honest agreement (nozzle 8 on feeder 5, nozzle 1 on feeder 75) stays «no»',
      g(8, 3) === 'other' && g(8, 4) === 'other' && g(1, 76) === 'other' && g(8, 5) === 'no' && g(1, 75) === 'no', [g(8, 3), g(8, 4), g(1, 76), g(8, 5), g(1, 75)].join());
    const why = h.page('reachWhyNo(8, 3, reachPair(8, 3))');
    report('... the sentence says the arithmetic refuses it too but not at the end the declaration describes, and gives the arithmetic\'s own reason', why.includes('نه از همان سر حرکتی که اعلام می‌گوید') && why.includes('حد بالای Y برابر ۵۰۰'), why);
    const out = h.text('reachOut');
    report('... the card does not call it agreement: it names feeders 3 and 4 as refused from another side, agrees with 1, 2, 5, 6, goes amber',
      out.includes('حساب هندسه با فیدرهای ۱ تا ۲، ۵ تا ۶ موافق است') && out.includes('حساب هندسه فیدرهای ۳ تا ۴ را هم رد می‌کند ولی نه از همان سر حرکت X') && !out.includes('با همهٔ آنها موافق است (همان سر حرکت X). \n') && h.cls('reachOut').includes('tpv-warn'), out);
  }

  // e3. the card is green only when every declared pair is judged and agreed
  {
    const calAll = calOf(); Object.values(calAll.nozzles).forEach(z => { z.calibrated = true; });
    const f = feedersOf(); f['2'] = rec(100, 200);   // one datum, every pocket taught but 22 and 62
    const h = await fresh({ cal: calAll, view: viewOf(f) });
    h.page("machineState.datum_id = 'D1'");
    await h.page('reachEnsure(true)');
    report('with every offset measured, one datum, and all four declarations agreed by the arithmetic the card is green (control for the next)', h.cls('reachOut').includes('tpv-ok') && !h.cls('reachOut').includes('tpv-warn'), h.cls('reachOut') + ' | ' + h.text('reachOut'));
    const g = feedersOf(); g['2'] = rec(100, 200);
    for (let i = 1; i <= 6; i++) delete g[String(i)];
    const h2 = await fresh({ cal: calAll, view: viewOf(g) });
    h2.page("machineState.datum_id = 'D1'");
    await h2.page('reachEnsure(true)');
    report('... with the pockets of feeders 1 to 6 not taught the arithmetic cannot judge nozzle 8 there, so the card is amber although everything else is clean', h2.cls('reachOut').includes('tpv-warn') && h2.text('reachOut').includes('حساب هندسه هنوز چیزی نمی‌تواند بگوید'), h2.cls('reachOut'));
  }

  // e4. what is counted and what is called «none»
  {
    const g = feedersOf();
    for (let i = 1; i <= 6; i++) delete g[String(i)];
    const h = await fresh({ view: viewOf(g) });
    await h.page('reachEnsure(true)');
    const out = h.text('reachOut');
    report('the first line counts only the feeders that were examined: with 1 to 6 untaught it says ۷۲ examined and ۲۱ losing (10, 34 to 46 and 74 to 80), not the 6 declared ones that were never looked at',
      out.startsWith('۷۲ فیدر آموزش‌داده‌شده بررسی شد؛ ۲۱ فیدر دست‌کم یک نازل را از دست می‌دهد.'), out.split('\n')[0]);
    const h0 = await fresh({ view: viewOf({}) });
    await h0.page('reachEnsure(true)');
    const o0 = h0.text('reachOut'), nb = h0.markup('reachNozzleBody');
    const row = n => textOf(nb.split('</tr>').find(r => r.includes(`<b>N${n} (`)) || '');
    report('with no pocket taught at all the card says so instead of «all nozzles reach all of them», and no nozzle is called «none lost» (except by declaration: N8 and N1 list theirs)',
      o0.startsWith('جای جیب هیچ فیدری آموزش داده نشده است') && !nb.includes('هیچ') && row(5).includes('نامعلوم') && row(8).includes('۱ تا ۶، ۴۱ تا ۴۶') && row(1).includes('۳۴ تا ۴۰، ۷۴ تا ۸۰'), o0.split('\n')[0] + ' // ' + row(5));
    const noOff = calOf(); delete noOff.nozzles['5'];
    const h5 = await fresh({ cal: noOff });
    await h5.page('reachEnsure(true)');
    const nb5 = h5.markup('reachNozzleBody');
    const r5 = textOf(nb5.split('</tr>').find(r => r.includes('<b>N5 (')) || ''), r3 = textOf(nb5.split('</tr>').find(r => r.includes('<b>N3 (')) || '');
    report('a nozzle with no offset is «نامعلوم» in the lost column even though the frame is fine (nozzle 5), and a nozzle that was examined and loses nothing is «هیچ» (nozzle 3); the first line says some pairs cannot be worked out only when nothing is lost',
      r5.includes('نامعلوم') && !r5.includes('هیچ') && r3.includes('هیچ'), r5 + ' // ' + r3);
  }

  // e5. a refusal never says «no nozzle reaches» when the others are only unknown
  {
    const h = await fresh({ cal: { throws: true }, view: { throws: true } });
    setComps(h, [comp('R1', 3, null)]);
    h.page("document.getElementById('groupAssign').checked = false");
    await h.page("assignFeederNozzle(0, 'nozzle', '8')");
    const t = h.text('refusalToast');
    const pair = 'نازل ۸ به فیدر ۳ نمی‌رسد';
    report('with nothing read, choosing nozzle 8 for feeder 3 does not claim that no nozzle reaches it (the others are unknown, not refused), says so, and opens with the pair sentence once',
      !t.includes('هیچ نازلی به فیدر ۳ نمی‌رسد') && t.includes('هنوز چیزی نمی‌تواند بگوید') && t.includes('رد نشده‌اند') && t.split(pair).length === 2, t);
    const d = await fresh();
    await d.page('reachEnsure(true)');
    setComps(d, [comp('R1', 3, null)]);
    d.page("document.getElementById('groupAssign').checked = false");
    await d.page("assignFeederNozzle(0, 'nozzle', '8')");
    const t2 = d.text('refusalToast');
    report('with the numbers read, the same refusal lists the nozzles that do reach feeder 3 (1 to 4) and opens with the pair sentence once', t2.includes('نازل‌هایی که به فیدر ۳ می‌رسند: ۱ تا ۴') && t2.split(pair).length === 2, t2);
  }

  // f. the declaration is not widened: a pair next to it is judged by the numbers alone
  {
    const h = await fresh();
    await h.page('reachEnsure(true)');
    report('feeder 7 for nozzle 8 and feeder 73 for nozzle 1 are not declared: each carries no declaration and goes by the numbers (nozzle 8 on 7 is ok, nozzle 1 on 73 is ok)',
      h.page('reachPair(8, 7).declared') === undefined && h.page('reachPair(8, 7).state') === 'ok' && h.page('reachPair(1, 73).declared') === undefined && h.page('reachPair(1, 73).state') === 'ok');
    report('the declared set can only be read, never written, by the page: the block has no assignment to REACH_DECLARED and no splice/push on it', (() => { const b = blkCode; return !/REACH_DECLARED\s*(=[^=]|\.(push|pop|splice|shift|unshift|length\s*=))/.test(b.replace('const REACH_DECLARED = Object.freeze([', '')); })());
  }
}

// --- 8. the read fails: what was read stays, and it says so ---
{
  const h = await fresh();
  await h.page('reachEnsure(true)');
  h.cal = { throws: true };
  await h.page('reachEnsure(true)');
  report('a lost calibration read keeps the earlier numbers (nozzle 6 on feeder 3 is still refused), and the card says it was not read and may be stale',
    h.page('reachPair(6, 3).state') === 'no' && h.page('REACH.problem').includes('فایل کالیبراسیون') && h.text('reachOut').includes('کهنه'), h.text('reachOut'));
  h.cal = calOf(); h.view = { garbage: true };
  await h.page('reachEnsure(true)');
  report('a pockets answer that is not the cycle data keeps the earlier pockets and says so', h.page('reachPair(6, 3).state') === 'no' && h.page('REACH.problem').includes('جای جیب فیدرها'), h.page('REACH.problem'));
  h.cal = { error: 'Calibration file is unreadable' }; h.view = viewOf(feedersOf());
  await h.page('reachEnsure(true)');
  report('a calibration answer that is a refusal is not taken for a calibration', h.page('REACH.problem').includes('فایل کالیبراسیون') && h.page('reachPair(6, 3).state') === 'no');
  const h2 = await fresh({ cal: { throws: true }, view: { throws: true } });
  await h2.page('reachEnsure(true)');
  setComps(h2, [comp('R1', 3, null)]);
  h2.page("document.getElementById('groupAssign').checked = false");
  await h2.page("assignFeederNozzle(0, 'nozzle', '6')");
  report('with nothing ever read, an assignment goes through (the server run check judges it) and the card says it has nothing; the page does not throw', JSON.stringify(pairs(h2)) === JSON.stringify([[3, 6]]) && h2.text('reachOut').includes('حساب نمی‌شود') && h2.errors.length === 0, h2.text('reachOut'));
}

// --- 9. one read at a time, and a redraw only for a change ---
{
  const h = await fresh();
  const k = h.requests.length;
  const a = h.page('reachEnsure(true)'), b = h.page('reachEnsure(true)'), c = h.page('reachEnsure(false)');
  await Promise.all([a, b, c]);
  report('three calls while a read is out share it: two requests in all (one per file)', reads(h, k).length === 2, String(reads(h, k).length));
  setComps(h, [comp('R1', 3, 2)]);
  h.page("globalThis.__redraws = 0; { const o = renderPlacementTable; renderPlacementTable = function () { __redraws++; return o.apply(this, arguments); }; }");
  await h.page('reachEnsure(true)');
  report('a read that finds the same numbers redraws nothing (a redraw would close a list being clicked)', h.page('__redraws') === 0, String(h.page('__redraws')));
  const f = feedersOf(); f['3'] = rec(300, 200);
  h.view = viewOf(f);
  await h.page('reachEnsure(true)');
  report('a read that finds a changed pocket redraws the table once', h.page('__redraws') === 1, String(h.page('__redraws')));
  report('the first table with parts in it starts the one read by itself (the page was opened on the placement tab)', await (async () => {
    const g = await fresh();
    const n = g.requests.length;
    setComps(g, [comp('R1', 3, 2)]);
    await g.advance(10);
    return reads(g, n).length === 2 && g.page('REACH.read') === true;
  })());
}

// --- 10. the manual form ---
{
  const h = await fresh();
  await h.page('reachEnsure(true)');
  setComps(h, []);
  const fill = (ref, fd, nz) => {
    const set = (id, v) => { h.el(id).value = v; };
    set('mRef', ref); set('mX', '10'); set('mY', '20'); set('mVal', '1k'); set('mPkg', '0402'); set('mRot', '0'); set('mSide', 'top'); set('mFeeder', fd); set('mNozzle', nz);
  };
  fill('M1', '3', '6');
  await h.page('addManualComponent(false)');
  report('the manual form refuses a pair that cannot be reached: the part is not added and the alert says so and that it was not added',
    h.page('components.length') === 0 && h.alerts.length === 1 && h.alerts[0].includes('نازل ۶ به فیدر ۳ نمی‌رسد') && h.alerts[0].includes('قطعه اضافه نشد') && !h.alerts[0].includes('هیچ تغییری اعمال نشد'), h.alerts.join(' | '));
  fill('M1', '3', '2');
  await h.page('addManualComponent(false)');
  report('... a reachable pair is added', h.page('components.length') === 1 && h.page('components[0].feeder') === 3 && h.page('components[0].nozzle') === 2);
  fill('M2', '3', '');
  await h.page('addManualComponent(false)');
  report('... a part with only a feeder, or only a nozzle, is added without a check', h.page('components.length') === 2);
}

// --- 10b. S1 (2026-11-11): nozzle 1 is the X/Y reference of the nozzle_1 frame: never «unmeasured», whatever its calibrated flag says ---
// The rule is calIsReference (the server's Test-NozzleXyReference for the file the page holds): nozzle 1, a file in the nozzle_1 frame (offset_frame says
// so or says nothing) and a stored offset that is exactly 0, 0. Nozzle 2 stays measured or factory by its own calibrated flag.
{
  const tableOf = async (cal) => {
    const h = await fresh({ cal, view: viewOf(feedersOf()) });
    h.page("machineState.datum_id = 'D1'");
    await h.page('reachEnsure(true)');
    const nb = h.markup('reachNozzleBody');
    const row = n => textOf((nb.split('</tr>').find(r => r.includes(`<b>N${n} (`)) || '').replace(/<\/t[dh]>/g, ' | '));
    return { h, row, out: h.text('reachOut'), off: n => h.page(`reachOffset(${n})`), gx: (n, f) => h.page(`reachPair(${n}, ${f}).gx`) };
  };
  // (a) nozzle 1 with calibrated false (the bottom-camera focus was never measured): the reference, not factory, not in the unmeasured list
  { const c = calOf(); c.nozzles['1'].calibrated = false;
    const t = await tableOf(c);
    const t0 = await tableOf(calOf());   // the control: nozzle 1 calibrated true
    report('S1 reach: nozzle 1 with calibrated false is still the reference: its row says «نازل مرجع», never «کارخانه»', t.row(1).includes('نازل مرجع X/Y') && !t.row(1).includes('کارخانه') && !t.row(1).includes('اندازه‌گیری‌شده'), t.row(1));
    report('S1 reach: ... and the line of unmeasured offsets names nozzles 3 to 8, not 1 (nor 2, which is measured)', t.out.includes('پیش‌بینی است: ۳ تا ۸.'), t.out);
    report('S1 reach: ... reachOffset(1) is measured (so no reader of measured warns) and reference; nozzle 3 is neither', t.off(1).measured === true && t.off(1).reference === true && t.off(3).measured === false && t.off(3).reference === false, JSON.stringify([t.off(1), t.off(3)]));
    report('S1 reach: ... and no value changes by being called the reference: the offset is the stored 0, 0 and the gantry target for nozzle 1 on feeder 3 is the same as with calibrated true',
      t.off(1).x === 0 && t.off(1).y === 0 && Number.isFinite(t.gx(1, 3)) && t.gx(1, 3) === t0.gx(1, 3) && t.gx(2, 3) === t0.gx(2, 3), [t.gx(1, 3), t0.gx(1, 3)].join(' vs '));
    t.h.off(); t0.h.off(); }
  // (b) nozzle 2 factory vs measured: unchanged, and never the reference
  { const c = calOf(); c.nozzles['2'].calibrated = false;
    const t = await tableOf(c);
    report('S1 reach: nozzle 2 with calibrated false is «کارخانه» and listed among the unmeasured; with true it is «اندازه‌گیری‌شده» (the control of the table above), never the reference',
      t.row(2).includes('کارخانه') && !t.row(2).includes('نازل مرجع') && t.out.includes('پیش‌بینی است: ۲ تا ۸.') && t.off(2).reference === false && t.off(2).measured === false, t.row(2) + ' | ' + t.out);
    t.h.off(); }
  // (c) a stored nozzle 1 offset that is not 0, 0 in the nozzle_1 frame contradicts the frame: it is NOT the reference, it is read by calibrated as before
  { const c = calOf(); c.nozzles['1'].offset_x_mm = 0.4; c.nozzles['1'].calibrated = false;
    const t = await tableOf(c);
    report('S1 reach: nozzle 1 stored with X 0.4 (against the frame\'s definition) is not called the reference: «کارخانه», listed as unmeasured', t.row(1).includes('کارخانه') && !t.row(1).includes('نازل مرجع') && t.off(1).reference === false && t.off(1).measured === false && t.out.includes('پیش‌بینی است: ۱، ۳ تا ۸.'), t.row(1) + ' | ' + t.out);
    t.h.off(); }
  { const c = calOf(); c.nozzles['1'].offset_y_mm = -0.01; c.nozzles['1'].calibrated = true;
    const t = await tableOf(c);
    report('S1 reach: ... with Y -0.01 and calibrated true it is «اندازه‌گیری‌شده» by its flag, still not the reference', t.row(1).includes('اندازه‌گیری‌شده') && !t.row(1).includes('نازل مرجع') && t.off(1).reference === false && t.off(1).measured === true, t.row(1));
    t.h.off(); }
  // (d) the frame and the shape of the offset: a legacy frame, a text zero, a missing nozzle 1, another nozzle at zero
  { const h = await fresh();
    const isRef = (n, cal) => h.page(`calIsReference(${n}, ${JSON.stringify(cal)})`);
    const base = () => calOf();
    const legacy = base(); legacy.offset_frame = 'top_camera_legacy';
    const noFrame = base(); delete noFrame.offset_frame;
    const nullFrame = base(); nullFrame.offset_frame = null;
    const textZero = base(); textZero.nozzles['1'].offset_x_mm = '0';
    const noNoz1 = base(); delete noNoz1.nozzles['1'];
    const n2zero = base(); n2zero.nozzles['2'].offset_x_mm = 0;
    const negZero = base(); negZero.nozzles['1'].offset_x_mm = -0;
    report('S1 calIsReference: true for nozzle 1 in the nozzle_1 frame at 0, 0 (also with offset_frame absent or null, as reachFrame reads it, and with -0)', isRef(1, base()) === true && isRef(1, noFrame) === true && isRef(1, nullFrame) === true && isRef(1, negZero) === true, [isRef(1, base()), isRef(1, noFrame), isRef(1, nullFrame), isRef(1, negZero)].join());
    report('S1 calIsReference: false in the legacy frame, for a text "0", for a file with no nozzle 1, for nozzle 2 even at 0, 0, for no file and for a file with no nozzles',
      isRef(1, legacy) === false && isRef(1, textZero) === false && isRef(1, noNoz1) === false && isRef(2, n2zero) === false && h.page('calIsReference(1, null)') === false && h.page('calIsReference(1, {})') === false && h.page('calIsReference(1, { nozzles: null })') === false,
      [isRef(1, legacy), isRef(1, textZero), isRef(1, noNoz1), isRef(2, n2zero)].join());
    // The nozzle must be the NUMBER 1: the text '1' (and 1.0 written as text, true) is not nozzle 1. Each is asked of a real, valid calibration object (not of a
    // null one, which would answer false before the comparison is reached), so only the strict comparison can make these false.
    report('S1 calIsReference: the nozzle is the number 1 only: the text "1", true and 1.5 are not, asked of a valid nozzle_1 file where the number 1 is',
      isRef(1, base()) === true && isRef("'1'", base()) === false && isRef('true', base()) === false && isRef(1.5, base()) === false && isRef("'1.0'", base()) === false,
      [isRef(1, base()), isRef("'1'", base()), isRef('true', base()), isRef(1.5, base())].join());
    h.off(); }
}

// --- 11. the pages' own start: nothing else changed in how the tab opens ---
{
  const h = await fresh();
  report('the page keeps its shape: no error after booting and drawing the card with nothing read', (() => { h.page('reachRender()'); return h.errors.length === 0 && h.text('reachOut').includes('هنوز از سرور خوانده نشده'); })());
  report('the card\'s own «خواندن دوباره از سرور» reads again', await (async () => { const n = h.requests.length; await h.page('reachReload()'); return reads(h, n).length === 2; })());
}

for (const h of pageRuns) h.off();
done();
