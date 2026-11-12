// Offline test of the two buttons that SEND a nozzle's tip over a feeder's pocket or a placement part: «بردن نوک نازل کاری روی جیب»
// (the feeders card, tipGoFeeder) and «بردن نوک نازل روی این قطعه» (the placement tab, tipGoComponent). Both ask the read-only tip
// preview first, then POST /api/nozzle/go-feeder or /api/nozzle/go-tip, then wait for the status to say the gantry is idle with its
// counter on the target (the wait «برو ببین» makes). The page's one inline script runs unchanged in a node vm against a stand-in DOM, a
// fake clock and a fake server that answers on localhost:8080 only. Nothing is contacted and nothing moves.
//
//   node scripts/test_tip_go_page.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it proves: the buttons are in the page once each, carry data-motion and call routines of the page (pageMotion); the TIPGO
// block reaches only the two move routes (and the preview through tpvGet), never writes a file or moves a nozzle; a clean target goes
// after one preview; an unmeasured offset or a stale datum is asked about first; a target past the soft limits, a refused or lost
// preview, no feeder, no component, no board origin or no nozzle send nothing; a refused, lost or unreadable move answer is shown as
// such and the move is still waited for when it may have been sent; the wait ends on STOP or on its limit with the cause named; the
// pending flag keeps ▼ and a second press out; the copy offset of a panel is applied; and nothing but the two moves was POSTed.
//
// WARNING Nothing here is a safety function. A green run says the page asks what it should, sends what it should and shows what the
// server answered; it says nothing about the machine, about where a tip really is, or about the PowerShell side (no pwsh here). The
// standing residuals are unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no guard
// interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2)
// undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not
// verified here: a real browser, and anything on the machine.
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const pagePath = resolve(process.argv[2] || join(here, '..', 'webui', 'index.html'));
const serverPath = resolve(process.argv[3] || join(here, '..', 'webui-server.ps1'));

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

const server = readFileSync(serverPath, 'utf8').replace(/^﻿/, '');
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
    z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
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
    confirm: m => { confirms.push(String(m)); return answer.value; }, alert: () => {}, prompt: () => null,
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
    requests, errors, rules, clock, settle, advance, document, confirms, answer,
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

// The Persian sentences of the page's refusal codes, read from the page itself.
const fa0 = html.indexOf('const REFUSAL_CODE_FA = {');
const fa1 = html.indexOf('\n};', fa0);
const faBlock = new Map([...html.slice(fa0, fa1).matchAll(/^  ([a-z][a-z0-9_]*): '([^']*)'/gm)].map(m => [m[1], m[2]]));

// ============================== the page: the buttons as built ==============================
const tabFeeders = html.indexOf('<div class="view-panel" id="tab-feeders">');
const tabPlacement = html.indexOf('<div class="view-panel active" id="tab-placement">');
const tabCalib = html.indexOf('<div class="view-panel" id="tab-calib">');
const verifyAt = html.indexOf('id="verifyPanel"');
const placeGoAt = html.indexOf('id="tipGoPlaceBtn"');
report('the placement tab has the button «بردن نوک نازل روی این قطعه» once, in the position verification panel',
  (html.match(/\sid="tipGoPlaceBtn"/g) || []).length === 1 && tabPlacement > 0 && placeGoAt > verifyAt && placeGoAt < tabCalib);
const goTag = (/<button\b[^>]*\bid="tipGoPlaceBtn"[^>]*>/.exec(html) || [''])[0];
const goLabel = (html.slice(html.indexOf(goTag) + goTag.length).split('</button>')[0] || '').trim();
report('... it carries data-motion (it moves the gantry) and calls tipGoComponent()', /\sdata-motion[\s>]/.test(goTag) && goTag.includes('onclick="tipGoComponent()"'));
report('... it reads «بردن نوک نازل روی این قطعه»', goLabel === 'بردن نوک نازل روی این قطعه', goLabel);
report('... its output is next to it, and the preview button beside it is still the preview (no data-motion, tpvPreviewComponent)',
  (html.match(/\sid="tipGoPlaceOut"/g) || []).length === 1 && /<button class="btn" id="tpvPlaceBtn" onclick="tpvPreviewComponent\(\)"/.test(html));
const fdhDetailSrc = code.slice(code.indexOf('function fdhRenderDetail()'), code.indexOf('function fdhRenderBoard()'));
report('the feeder panel, drawn by fdhRenderDetail, has the button «بردن نوک نازل کاری روی جیب» once, with data-motion, calling tipGoFeeder()',
  (fdhDetailSrc.match(/onclick="tipGoFeeder\(\)"/g) || []).length === 1 && /<button data-motion class="btn" onclick="tipGoFeeder\(\)">بردن نوک نازل کاری روی جیب<\/button>/.test(fdhDetailSrc));
report('... and says beside it that it takes the nozzle chosen in the card, moves the gantry and does not lower the nozzle',
  fdhDetailSrc.includes('نوک آن نازل (نه دوربین بالا) روی جیب ثبت‌شده بیفتد') && fdhDetailSrc.includes('نازل را پایین نمی‌آورد'));

// ============================== the TIPGO block: what it may reach ==============================
const b0 = code.indexOf('// === TIPGO BEGIN ===');
const b1 = code.indexOf('// === TIPGO END ===');
const blk = code.slice(b0, b1);
report('the block is found between its markers, after the preview block and before the run-plan block', b0 > code.indexOf('// === TPV END ===') && b1 > b0 && b1 < code.indexOf('// === RPL BEGIN ==='));
const blkCode = blk.replace(/\/\/[^\n]*/g, '');
const routes = uniq([...blkCode.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block names exactly two routes, /api/nozzle/go-feeder and /api/nozzle/go-tip (found: ' + routes.join(', ') + '); the preview is asked through tpvGet',
  JSON.stringify(routes) === JSON.stringify(['/api/nozzle/go-feeder', '/api/nozzle/go-tip']) && /tpvGet\(p\.query\)/.test(blkCode));
report('... every request goes through serverFetch (so STOP aborts it), never a bare fetch and never api()', (blkCode.match(/serverFetch\(/g) || []).length === 1 && !/\bfetch\(/.test(blkCode.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(blkCode));
report('... the one POST is the move, and nothing is written: no feeder, cycle, calibration or journal route, and no nozzle Z call',
  (blkCode.match(/method: 'POST'/g) || []).length === 1 && !/\/api\/(feeder|cycle|head|calibration|jog|moveto|pump|run|journal)|jogNozZ|nozToTop|moveCameraTo|writeFile|localStorage|sessionStorage/.test(blkCode));
report('the block has no timer of its own (the wait is waitUntilStopped), no markup written from data, no eval',
  !/\bset(Interval|Timeout)\b|innerHTML|insertAdjacentHTML|outerHTML|document\.write|\beval\(|new Function/.test(blkCode));
const wrapped = [...code.matchAll(/^async function ([A-Za-z0-9_]+)\(([^)]*)\) \{ return pageMotion\('([A-Za-z0-9_]+)', \(\) => ([A-Za-z0-9_]+)Run\(([^)]*)\)\); \}$/gm)].filter(m => m[1].startsWith('tipGo'));
report('both buttons are routines of the page: tipGoFeeder and tipGoComponent are the wrapper shape pageMotion(NAME, () => NAMERun()), each followed by its Run',
  JSON.stringify(wrapped.map(m => m[1]).sort()) === JSON.stringify(['tipGoComponent', 'tipGoFeeder']) && wrapped.every(m => m[1] === m[3] && m[4] === m[1] && new RegExp(`^async function ${m[1]}Run\\(`, 'm').test(code)));
const paFa = /const PAGE_MOTION_FA = \{([\s\S]*?)\n\};/.exec(code);
report('PAGE_MOTION_FA names both in Persian (so a 0201 plan can say which routine it refused)', !!paFa && /tipGoFeeder: '[^']*[؀-ۿ][^']*'/.test(paFa[1]) && /tipGoComponent: '[^']*[؀-ۿ][^']*'/.test(paFa[1]));
report('the block restates the residuals (E-stop single-channel and the only stop to reach all three controllers, EDM, 106r, racking, vendor boards)',
  /single-channel/.test(blk) && /only stop known to reach all three controllers/.test(blk) && /EDM/.test(blk) && /106r/.test(blk) && /racking/.test(blk) && /acknowledge nothing/.test(blk));
const prevBlock = code.slice(code.indexOf('// === TPV BEGIN ==='), code.indexOf('// === TPV END ==='));
report('the preview block is untouched in kind: still no pageMotion, no go route, no POST', !/pageMotion|PAGE_MOTION|nozzle\/go|method: 'POST'/.test(prevBlock));
report('the server has both routes, POST only, and the busy list does not let them through a run',
  /\$urlPath -eq "\/api\/nozzle\/go-feeder" -and \$method -eq "POST"/.test(server) && /\$urlPath -eq "\/api\/nozzle\/go-tip" -and \$method -eq "POST"/.test(server)
  && !/readOnly = @\([^)]*nozzle\/go/.test(server));

// ============================== the page in a vm, with a fake server ==============================
const TARGET = { x: 288.5, y: 47 };
const PREVIEW_OK = { ok: true, nozzle: 2, point_kind: 'feeder', feeder: 3, point: { x: 300, y: 50 }, gantry_target: TARGET, tip_offset_mm: { x: 11.5, y: 3 },
  tip_predicted: true, offset_measured: true, soft_limit_problem: '', datum_current: true, motion: false, written: false, message: 'Preview only: nothing moved.' };
const GO_OK = { success: true, message: "Nozzle 2: the tip is moving over feeder 3's pocket (gantry target X 288.5, Y 47 mm)", feeders: { feeders: {} }, cycle: {} };
process.setMaxListeners(100);   // one listener per booted page (the harness removes them in the end)
const pageRuns = [];
// A page with a feeder 3 selected, nozzle 2 chosen, and the fake server answering the preview and the move.
// opts: preview (body), go (body or {throws} / {garbage}), stat (the counter the status reports).
async function fresh(opts = {}) {
  const h = await bootPage();
  pageRuns.push(h);
  h.bootEnd = h.requests.length;   // what the page's own start-up sent (stats and the like) is not this test's business
  h.stat = { x: opts.stat ? opts.stat.x : TARGET.x, y: opts.stat ? opts.stat.y : TARGET.y, moving: opts.stat ? !!opts.stat.moving : false };
  h.rules.push({ match: r => r.path === '/api/status' && r.method === 'POST', reply: () => ({ body: { ...baseStatus(), ...h.stat } }) });
  if (opts.preview !== false) h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: clone(opts.preview || PREVIEW_OK) }) });
  if (opts.go !== false) h.rules.push({ match: r => r.path.startsWith('/api/nozzle/go-'), reply: () => (opts.go && (opts.go.throws || opts.go.garbage) ? opts.go : { body: clone(opts.go || GO_OK) }) });
  h.page('FDH.sel = 3; FDH.nozzle = 2;');
  return h;
}
const goReqs = (h, from = 0) => h.requests.slice(from).filter(r => r.path.startsWith('/api/nozzle/go-'));
const prevReqs = (h, from = 0) => h.requests.slice(from).filter(r => r.path === '/api/nozzle/tip-preview');
// Runs expr (a promise) to its end, letting the fake clock run (the wait polls the status every 150 ms).
async function drive(h, expr, maxMs = 45000) {
  let finished = false, result;
  const p = Promise.resolve(h.page(expr)).then(v => { finished = true; result = v; });
  for (let t = 0; !finished && t < maxMs; t += 100) await h.advance(100);
  await p;
  return result;
}

// --- 1. the page boots; opening it sends no move ---
{
  const h = await fresh();
  report('the page runs its inline script in the vm with no uncaught error, and opening it sends no move', h.errors.length === 0 && goReqs(h).length === 0, h.errors.map(e => String(e && e.message)).join(' | '));
}

// --- 2. the feeders card: a clean target goes at once, in this order: preview, move, waiting for the counter ---
{
  const h = await fresh();
  const from = h.requests.length;
  const r = await drive(h, 'tipGoFeeder()');
  const pv = prevReqs(h, from), gv = goReqs(h, from);
  report('a clean target (offset measured, datum current, inside the limits) asks no confirm and sends one preview GET then one move POST',
    r === true && h.confirms.length === 0 && pv.length === 1 && pv[0].method === 'GET' && gv.length === 1 && gv[0].method === 'POST', JSON.stringify([r, h.confirms, pv.length, gv.map(x => x.method + ' ' + x.path)]));
  report('... the preview asks nozzle=2 and id=3, and the move is POST /api/nozzle/go-feeder with the same nozzle and id (the working nozzle and the selected feeder)',
    pv[0].query.nozzle === '2' && pv[0].query.id === '3' && !('x' in pv[0].query) && gv[0].path === '/api/nozzle/go-feeder' && gv[0].query.nozzle === '2' && gv[0].query.id === '3', JSON.stringify([pv[0].search, gv[0].search]));
  report('... the preview came before the move', h.requests.indexOf(pv[0]) < h.requests.indexOf(gv[0]));
  const t = h.text('fdhOut');
  report('... the card says the status read the gantry idle with the counter on the target (X ۲۸۸٫۵، Y ۴۷), names nozzle ۲ and feeder ۳',
    t.includes('وضعیت می‌گوید گانتری ایستاده') && t.includes('X ۲۸۸٫۵، Y ۴۷') && t.includes('نوک نازل ۲') && t.includes('جیب فیدر ۳'), t);
  report('... and says it is only a reading, that the tip\'s place is predicted, and to look with the eye (never that the tip arrived)',
    t.includes('این فقط خواندن شمارنده است') && t.includes('پیش‌بینی شده، نه اندازه‌گیری') && t.includes('با چشم ببینید') && !/نوک روی جیب رسید|رسید/.test(t), t);
  report('... a clean, unsurprised result is shown as ok', h.cls('fdhOut').includes('fdh-ok'), h.cls('fdhOut'));
  report('... pending ends: FDH.visiting is false, no routine is left in PAGE_MOTION, and the card is not busy', h.page('FDH.visiting') === false && h.page('pageMotionCodes().length') === 0 && h.page('TIPGO.busy') === false);
}

// --- 2b. the owner's declared physical facts: a nozzle that cannot reach a feeder is not sent to it, whatever the preview says ---
{
  const decl = async (nz, fd) => {
    const h = await fresh();   // the fake server's preview says the target is inside the limits and the move is accepted
    h.page(`FDH.sel = ${fd}; FDH.nozzle = ${nz};`);
    const from = h.requests.length;
    const r = await drive(h, 'tipGoFeeder()');
    return { h, r, from };
  };
  for (const [nz, fd] of [[8, 3], [8, 1], [8, 6], [8, 41], [8, 46], [1, 34], [1, 40], [1, 74], [1, 80]]) {
    const { h, r, from } = await decl(nz, fd);
    const t = h.text('fdhOut');
    report(`nozzle ${nz} to feeder ${fd} (declared unreachable) sends nothing: no preview, no move, the card says why and that nothing was sent, no routine is left behind`,
      r === false && prevReqs(h, from).length === 0 && goReqs(h, from).length === 0
      && t.includes('اعلام کرده است') && t.includes('هیچ فرمان حرکتی فرستاده نشد') && h.cls('fdhOut').includes('fdh-bad') && h.page('TIPGO.busy') === false && h.page('pageMotionCodes().length') === 0, t);
  }
  for (const [nz, fd] of [[8, 7], [8, 40], [8, 47], [1, 73], [1, 33], [1, 41], [2, 3], [7, 3], [7, 44], [2, 36]]) {
    const { h, r, from } = await decl(nz, fd);
    report(`nozzle ${nz} to feeder ${fd} (not declared) is not held back by this: the preview is asked and the move is sent`, r === true && prevReqs(h, from).length === 1 && goReqs(h, from).length === 1, JSON.stringify([r, prevReqs(h, from).length, goReqs(h, from).length]));
  }
}

// --- 3. while it waits it is a routine of the page, pending, and ▼ is refused ---
{
  const h = await fresh({ stat: { x: 1, y: 1, moving: true } });
  const p = Promise.resolve(h.page('tipGoFeeder()'));
  let finished = false; p.then(() => { finished = true; });
  await h.advance(600);
  const during = { codes: h.page('pageMotionCodes()'), visiting: h.page('FDH.visiting'), busy: h.page('TIPGO.busy'), finished };
  report('while the gantry has not reached the target it is registered as the routine tipGoFeeder, pending (FDH.visiting) and busy, and not finished',
    JSON.stringify(during.codes) === JSON.stringify(['tipGoFeeder']) && during.visiting === true && during.busy === true && !during.finished, JSON.stringify(during));
  const k = h.requests.length;
  const again = await h.page('tipGoFeeder()');
  report('a second press meanwhile is refused (the page\'s routine registry and the pending flag), and sends nothing', again === false && goReqs(h, k).length === 0 && prevReqs(h, k).length === 0 && h.text('fdhOut').includes('هنوز تمام نشده'), h.text('fdhOut'));
  const dn = await h.page('fdhJog(1)');
  report('▼ of the card is refused meanwhile: the pending move is a move the card must wait for', dn === false && h.text('fdhOut').includes('هنوز تمام نشده') && h.requests.slice(k).every(r => !r.path.startsWith('/api/head')), h.text('fdhOut'));
  h.stat = { x: TARGET.x, y: TARGET.y, moving: false };
  for (let t = 0; !finished && t < 3000; t += 100) await h.advance(100);
  await p;
  report('when the counter reaches the target the wait ends, and the flags are cleared', finished && h.page('FDH.visiting') === false && h.page('pageMotion' + 'Codes().length') === 0);
}

// --- 4. what is asked about before sending, and what is not sent at all ---
{
  const h = await fresh({ preview: { ...PREVIEW_OK, offset_measured: false } });
  h.answer.value = false;
  const from = h.requests.length;
  const r = await drive(h, 'tipGoFeeder()');
  report('an offset that is not measured is asked about (confirm), the question names the target and the unmeasured offset, and a «no» sends no move',
    r === false && h.confirms.length === 1 && h.confirms[0].includes('X ۲۸۸٫۵، Y ۴۷') && h.confirms[0].includes('اندازه‌گیری نشده') && h.confirms[0].includes('E-Stop') && goReqs(h, from).length === 0 && h.text('fdhOut').includes('فرستاده نشد'), JSON.stringify([r, h.confirms]));
  h.answer.value = true;
  const k = h.requests.length;
  const r2 = await drive(h, 'tipGoFeeder()');
  report('... and a «yes» sends the move, the result is shown as a warning (not green) because the tip\'s place is a prediction from an unmeasured offset', r2 === true && goReqs(h, k).length === 1 && h.cls('fdhOut').includes('fdh-warn') && !h.cls('fdhOut').includes('fdh-ok'), h.cls('fdhOut'));
}
// S1 (2026-11-11): the reference nozzle (nozzle 1: its offset is 0 by definition) is not asked about for its offset. The server answers offset_measured true and
// offset_reference true for it; a nozzle 2 whose offset is not measured is still asked about (the block above), and so is any answer that does not say measured.
{
  const REF = { ...PREVIEW_OK, nozzle: 1, offset_measured: true, offset_reference: true, gantry_target: { x: 290, y: 45 } };
  const h = await fresh({ preview: REF, stat: { x: 290, y: 45 } });
  h.page('FDH.nozzle = 1;');
  const from = h.requests.length;
  const r = await drive(h, 'tipGoFeeder()');
  const g = goReqs(h, from);
  report('S1: the reference nozzle (offset_reference true) goes over the pocket with no question about its offset: no confirm, one move sent for nozzle 1, shown as done',
    r === true && h.confirms.length === 0 && g.length === 1 && g[0].path === '/api/nozzle/go-feeder' && g[0].query.nozzle === '1' && g[0].query.id === '3' && h.cls('fdhOut').includes('fdh-ok'), JSON.stringify([r, h.confirms, g.map(x => x.search), h.cls('fdhOut')]));
  report('S1: ... and it still says the tip\'s place is a prediction from the file, to be looked at (the see-it sentence)', h.text('fdhOut').includes('پیش‌بینی شده، نه اندازه‌گیری') && h.text('fdhOut').includes('با چشم ببینید'), h.text('fdhOut'));
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, nozzle: 1, offset_measured: true, offset_reference: true, datum_current: false, feeder_datum_id: 'd1', datum_id: 'd2' } });
  h.page('FDH.nozzle = 1;');
  h.answer.value = false;
  const r = await drive(h, 'tipGoFeeder()');
  report('S1: a reference nozzle over a pocket taught under another datum is still asked about, for the datum only (no sentence about its offset), and a «no» sends no move',
    r === false && h.confirms.length === 1 && h.confirms[0].includes('دیتوم دیگری') && !h.confirms[0].includes('اندازه‌گیری نشده') && goReqs(h).length === 0, JSON.stringify(h.confirms));
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, nozzle: 1, offset_measured: false, offset_reference: true } });
  h.page('FDH.nozzle = 1;');
  h.answer.value = false;
  const r = await drive(h, 'tipGoFeeder()');
  report('S1: the question follows offset_measured, not offset_reference alone: an answer that says reference but not measured (the server never sends it) is asked about', r === false && h.confirms.length === 1 && h.confirms[0].includes('اندازه‌گیری نشده') && goReqs(h).length === 0, JSON.stringify(h.confirms));
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, offset_measured: false, offset_reference: false } });
  h.answer.value = false;
  const r = await drive(h, 'tipGoFeeder()');
  report('S1: nozzle 2 with an offset that is not measured and offset_reference false is asked about, as before (unchanged)', r === false && h.confirms.length === 1 && h.confirms[0].includes('آفست نازل ۲ اندازه‌گیری نشده') && goReqs(h).length === 0, JSON.stringify(h.confirms));
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, datum_current: false, feeder_datum_id: 'd1', datum_id: 'd2' } });
  h.answer.value = false;
  const r = await drive(h, 'tipGoFeeder()');
  report('a pocket taught under another datum is asked about with the datum sentence, and a «no» sends no move', r === false && h.confirms.length === 1 && h.confirms[0].includes('دیتوم دیگری') && goReqs(h).length === 0, JSON.stringify(h.confirms));
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, gantry_target: { x: 690, y: 47 }, soft_limit_problem: 'the gantry point X 690, Y 47 mm is outside the soft limits X 20..660, Y 20..500' } });
  const r = await drive(h, 'tipGoFeeder()');
  const t = h.text('fdhOut');
  report('a target outside the soft limits is not sent and not asked about: the card says where the gantry would have to go and shows the server\'s sentence',
    r === false && h.confirms.length === 0 && goReqs(h).length === 0 && t.includes('بیرون از حدهای نرم') && t.includes('X ۶۹۰') && t.includes('(the gantry point X 690') && h.cls('fdhOut').includes('fdh-bad'), t);
}
{
  const h = await fresh({ preview: { error: 'Cycle data refused: feeder 3 has no taught position yet - teach it first', code: 'feeder_not_taught' } });
  const r = await drive(h, 'tipGoFeeder()');
  report('a refused preview (feeder_not_taught) is shown in Persian under its code, and no move is sent', r === false && goReqs(h).length === 0 && h.text('fdhOut').includes(faBlock.get('feeder_not_taught')) && h.text('fdhOut').includes('هیچ فرمان حرکتی فرستاده نشد'), h.text('fdhOut'));
}
{
  const h = await fresh({ preview: { throws: true } });
  h.rules.length = 0;
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ throws: true }) });
  const r = await drive(h, 'tipGoFeeder()');
  report('a preview whose answer is lost sends no move and says so', r === false && goReqs(h).length === 0 && h.text('fdhOut').includes('جواب سرور به پیش‌نمایش نیامد'), h.text('fdhOut'));
}
{
  const h = await fresh({ preview: { ok: true, nozzle: 2 } });
  const r = await drive(h, 'tipGoFeeder()');
  report('a preview answer without a gantry target is not trusted: no move, and the card says the target was not read', r === false && goReqs(h).length === 0 && h.text('fdhOut').includes('خوانده نشد'), h.text('fdhOut'));
}
{
  const h = await fresh();
  h.page('FDH.sel = null;');
  const r = await drive(h, 'tipGoFeeder()');
  report('with no feeder selected it says so and sends nothing at all', r === false && h.requests.every(q => !q.path.startsWith('/api/nozzle/')) && h.text('fdhOut').includes('اول یک فیدر را از فهرست انتخاب کنید'), h.text('fdhOut'));
}
{
  const h = await fresh();
  h.page('autoRunning = true;');
  const r = await drive(h, 'tipGoFeeder()');
  report('while the page\'s own path test runs it says so and sends nothing (not even the preview)', r === false && h.requests.every(q => !q.path.startsWith('/api/nozzle/')) && h.text('fdhOut').includes('تست مسیر'), h.text('fdhOut'));
  const h2 = await fresh();
  h2.page('VCAL.busy = true;');
  const r2 = await drive(h2, 'tipGoFeeder()');
  report('while a 0201 calibration plan runs the routine does not start (pageMotion\'s own refusal), and sends nothing', r2 === false && h2.requests.every(q => !q.path.startsWith('/api/nozzle/')));
}

// --- 5. the server's refusal of the move, a lost answer, an answer not understood, STOP ---
{
  const h = await fresh({ go: { error: 'Nozzle down: 2 - raise it before moving the gantry more than 2 mm', armed: true } });
  const r = await drive(h, 'tipGoFeeder()');
  const t = h.text('fdhOut');
  report('a refusal of the move (a nozzle believed down) is shown in Persian (the page\'s sentence for that text: the nozzle is down, raise it first) with the server\'s English text under it',
    r === false && goReqs(h).length === 1 && t.includes('پایین است') && t.includes('اول نازل را بالا ببرید') && t.includes('(Nozzle down: 2') && h.cls('fdhOut').includes('fdh-bad'), t);
  report('... and a refused move leaves nothing pending', h.page('FDH.visiting') === false && h.page('TIPGO.busy') === false && h.page('pageMotionCodes().length') === 0);
}
{
  const h = await fresh({ go: { throws: true } });
  const r = await drive(h, 'tipGoFeeder()');
  const t = h.text('fdhOut');
  report('a move whose answer is lost is still waited for (it may have been sent): the card says it does not know, and what the status read',
    goReqs(h).length === 1 && t.includes('معلوم نیست فرمان فرستاده شده یا نه') && t.includes('وضعیت می‌گوید گانتری ایستاده') && h.cls('fdhOut').includes('fdh-warn'), t);
}
{
  const h = await fresh({ go: { garbage: true, body: null } });
  const r = await drive(h, 'tipGoFeeder()');
  report('a move answer that is not JSON is also waited for, and said not to be understood (never shown as a clean success)', goReqs(h).length === 1 && h.text('fdhOut').includes('خوانده نشد') && h.cls('fdhOut').includes('fdh-warn'), h.text('fdhOut'));
}
{
  const h = await fresh({ stat: { x: 1, y: 1, moving: false } });
  const r = await drive(h, 'tipGoFeeder()', 40000);
  const t = h.text('fdhOut');
  report('a gantry that never reaches the target: after FDH_VISIT_MS the card says it did not see the gantry stand on the target, what the last status read, and to use STOP or E-Stop',
    r === false && t.includes('ایستادن گانتری روی هدف دیده نشد') && t.includes('دور از هدف') && t.includes('E-Stop') && h.cls('fdhOut').includes('fdh-warn'), t);
  report('... and the pending flag is released afterwards', h.page('FDH.visiting') === false && h.page('TIPGO.busy') === false);
}
{
  const h = await fresh({ stat: { x: 1, y: 1, moving: true } });
  const p = Promise.resolve(h.page('tipGoFeeder()'));
  let finished = false; p.then(() => { finished = true; });
  await h.advance(500);
  h.page('stopCount++');
  for (let t = 0; !finished && t < 2000; t += 100) await h.advance(100);
  await p;
  report('a STOP pressed while it waits ends the wait with the STOP named as the cause, and claims no arrival', finished && h.text('fdhOut').includes('STOP یا Disarm زده شد') && !h.text('fdhOut').includes('وضعیت می‌گوید گانتری ایستاده'), h.text('fdhOut'));
}

// --- 6. the placement tab: the selected component's machine point, with its own nozzle ---
function placeSetup(h) {
  h.page("components = [{ ref: 'R1', val: '10k', pkg: '0402', x: 10, y: 20, rot: 0, side: 'top', feeder: 3, nozzle: 2, skip: false }]; selectedIdx = 0; selectedCopy = 0; boardOrigin = { x: 100, y: 50 }; fidResult = null;");
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, point_kind: 'point', feeder: null, point: { x: 110, y: 70 }, gantry_target: { x: 98.5, y: 67 } }, stat: { x: 98.5, y: 67 } });
  placeSetup(h);
  const from = h.requests.length;
  const r = await drive(h, 'tipGoComponent()');
  const pv = prevReqs(h, from), gv = goReqs(h, from);
  report('the placement button asks the preview for nozzle 2 at the machine point of R1 (board 10, 20 on origin 100, 50: X 110, Y 70) and then POSTs /api/nozzle/go-tip with the same point',
    r === true && pv.length === 1 && pv[0].query.nozzle === '2' && pv[0].query.x === '110' && pv[0].query.y === '70' && !('id' in pv[0].query)
    && gv.length === 1 && gv[0].method === 'POST' && gv[0].path === '/api/nozzle/go-tip' && gv[0].query.nozzle === '2' && gv[0].query.x === '110' && gv[0].query.y === '70', JSON.stringify([pv.map(x => x.search), gv.map(x => x.search)]));
  const t = h.text('tipGoPlaceOut');
  report('... its result is shown under the button, naming R1 and the nozzle, as only a counter reading', t.includes('R1') && t.includes('نوک نازل ۲') && t.includes('وضعیت می‌گوید گانتری ایستاده') && t.includes('این فقط خواندن شمارنده است'), t);
  report('... a clean result is plain ok (tpv-ok); the output of the preview button is left alone', h.cls('tipGoPlaceOut').includes('tpv-ok') && h.text('tpvPlaceOut') === '', h.cls('tipGoPlaceOut'));
  const k = h.requests.length;
  h.page("panel = { cols: 2, rows: 1, pitch_x: 80, pitch_y: 0, skip: [] }; selectedCopy = 1;");
  h.stat = { x: 178.5, y: 67, moving: false };
  h.rules.unshift({ match: r2 => r2.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ...PREVIEW_OK, point_kind: 'point', gantry_target: { x: 178.5, y: 67 } } }) });
  await drive(h, 'tipGoComponent()');
  const g2 = goReqs(h, k);
  report('on the second copy of a two-board panel the point moves by the copy offset (X 190, Y 70): the page\'s own conversion is used, and the card names the copy', g2.length === 1 && g2[0].query.x === '190' && g2[0].query.y === '70' && h.text('tipGoPlaceOut').includes('برد ۲'), JSON.stringify(g2.map(x => x.search)));
}
{
  const h = await fresh();
  placeSetup(h);
  const before = h.requests.length;
  h.page('selectedIdx = -1;');
  await drive(h, 'tipGoComponent()');
  report('with no component selected it says so and sends nothing', h.text('tipGoPlaceOut').includes('اول یک قطعه') && h.requests.slice(before).every(r => !r.path.startsWith('/api/nozzle/')));
  h.page('selectedIdx = 0; boardOrigin = null;');
  await drive(h, 'tipGoComponent()');
  report('with no board origin it says so and sends nothing (the machine point is not known)', h.text('tipGoPlaceOut').includes('مبدأ برد ثبت نشده') && h.requests.slice(before).every(r => !r.path.startsWith('/api/nozzle/')));
  h.page('boardOrigin = { x: 100, y: 50 }; components[0].nozzle = null;');
  await drive(h, 'tipGoComponent()');
  report('with no nozzle assigned to the component it says so and sends nothing', h.text('tipGoPlaceOut').includes('نازلی داده نشده') && h.requests.slice(before).every(r => !r.path.startsWith('/api/nozzle/')));
}
{
  const h = await fresh({ preview: { ...PREVIEW_OK, offset_measured: false, point_kind: 'point' } });
  placeSetup(h);
  h.answer.value = false;
  const r = await drive(h, 'tipGoComponent()');
  report('on the placement tab too, an unmeasured offset is asked about, and a «no» sends no move', r === false && h.confirms.length === 1 && h.confirms[0].includes('قطعهٔ R1') && goReqs(h).length === 0, JSON.stringify(h.confirms));
}

// --- 7. nothing but the two moves was written ---
{
  const writes = pageRuns.flatMap(h => h.requests.slice(h.bootEnd).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status').map(r => r.path));
  const bad = writes.filter(p => !['/api/nozzle/go-feeder', '/api/nozzle/go-tip'].includes(p));
  report('across the whole run the only POSTs other than the status poll were the two move routes (' + writes.length + ' POSTs)', writes.length >= 8 && bad.length === 0, uniq(bad).join(', '));
  report('and no request of the run named a machine address (192.168.x.x): loopback names only', pageRuns.every(h => h.requests.every(r => !/192\.168\./.test(r.origin))));
  report('no page error across the run', pageRuns.every(h => h.errors.length === 0), pageRuns.flatMap(h => h.errors).map(e => String(e && e.message)).slice(0, 3).join(' | '));
}
for (const h of pageRuns) h.off();
done();
