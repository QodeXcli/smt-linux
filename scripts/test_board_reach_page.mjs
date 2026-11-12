// Offline test of the placement table's board-reach mark (S4, 2026-11-11): for each part and its nozzle, can the gantry put that nozzle's tip over THIS PART on the
// board? The page works out where the part is on the machine (the board origin, the flips, the panel, the fiducial correction when one was read, rounded to the micron
// the way the run plan hands it to the server) and then does the server's arithmetic on it, G = P - top_link - offset_n against the soft limits, the limit itself inside
// (cycle.ps1 Get-RunGantryPoint and Test-RunInLimits). The page's one inline script runs unchanged in a node vm against a stand-in DOM, a fake clock and a fake server
// that answers on localhost:8080 only. Nothing is contacted and nothing moves.
//
//   node scripts/test_board_reach_page.mjs [path/to/index.html]
//
// What it proves: the arithmetic is ONE function the feeder pairs and the parts both use, and it is the server's (read out of cycle.ps1 here); a board near each of the four
// edges is judged part by part, a part exactly on a limit is reachable and a micron past it is not (after the same rounding the run plan does first); every one of those, and
// a panel of four boards read by fiducials with both axes flipped, is compared with an ORACLE that does the server's arithmetic in exact decimals, on the very points the
// page's own run plan sends (buildRunPlan's placements); a part over a panel is judged on every board that is placed and the boards it is out on are named; what the
// numbers cannot judge is «unknown» with the reason (no origin, no calibration read, no top_link, a calibration in the old frame, no soft limits, no offset for that
// nozzle, a coordinate that is not a number, no board placed) and is never marked reachable or refused; a part that is left out, is on the bottom layer or has no nozzle
// is «not applicable»; the mark follows the flips, the panel and the fiducial correction when they change; the nozzle's offset is labelled for what it is (the reference
// nozzle, measured, or the factory seed that nobody measured) and every text says PREDICTED, not measured and not a clearance to move; and the mark only READS: it is a span (no
// button), it refuses nothing, the page sent no request for it, and nothing was written anywhere.
//
// WARNING Nothing here is a safety function. A green run says the page predicts what the run check would say about the same part, from the numbers it holds; it says nothing
// about where a nozzle tip or a board really is, and a mark is a prediction, never a clearance. The standing residuals are unchanged: a single-channel E-stop that needs a
// person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit
// (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a
// Z lift is unproven. Not verified here: a real browser, PowerShell 5.1, and anything on the machine.
import { spawnSync } from 'node:child_process';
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
const PERSIAN = /[؀-ۿ]/;
const BAD_WORDS = /undefined|NaN|\[object|null/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const uniq = a => [...new Set(a)].sort();
const strip = t => t.split('\n').map(l => l.replace(/\/\/.*$/, '')).join('\n');
const once = (t, s) => t.indexOf(s) >= 0 && t.indexOf(s, t.indexOf(s) + 1) < 0;
const count = (t, s) => t.split(s).length - 1;

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const cycleText = readFileSync(join(here, '..', 'cycle.ps1'), 'utf8').replace(/^﻿/, '');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

// ============================== the text: one arithmetic, no request, a mark and no button ==============================
const b0 = code.indexOf('// === REACH BEGIN ===');
const b1 = code.indexOf('// === REACH END ===');
const blk = code.slice(b0, b1);
const s0 = blk.indexOf("// ---- The placement table's board-reach mark (S4)");
const s1 = blk.indexOf('// The sentence that refuses an assignment.');
const sect = blk.slice(s0, s1);
const sectCode = strip(sect);
report('the board-reach mark lives in the REACH block, between the feeder-pair mark and the refusal sentence', b0 > 0 && b1 > b0 && s0 > 0 && s1 > s0);
const formula = 'reachRound3((p.x - fr.top.x) - o.x)';
report('THE arithmetic is written once: the page has one line that works out G = (P - top_link) - offset (reachCompute), and both the feeder pairs (reachGeometry) and the board parts (reachBoardGeometry) call it',
  count(strip(code), formula) === 1 && /function reachCompute\(fr, o, p\)/.test(code) && /function reachGeometry\(n, f\) \{[\s\S]*?reachCompute\(fr, o, p\)[\s\S]*?\n\}/.test(code) && /function reachBoardGeometry\(c, k\) \{[\s\S]*?reachCompute\(fr, o, p\)[\s\S]*?\n\}/.test(code));
report('the server\'s arithmetic is what cycle.ps1 says: G = Round(X - top_link - offset, 3) with the .NET half-to-even, and a limit is inclusive (-ge, -le)',
  /\[Math\]::Round\(\$tx - \[double\]\$topLink\.x - \[double\]\$off\.x, 3\)/.test(cycleText) && /\[Math\]::Round\(\$ty - \[double\]\$topLink\.y - \[double\]\$off\.y, 3\)/.test(cycleText)
  && /\$x -ge \[double\]\$lim\.x_min -and \$x -le \[double\]\$lim\.x_max -and \$y -ge \[double\]\$lim\.y_min -and \$y -le \[double\]\$lim\.y_max/.test(cycleText));
report('the section sends nothing and moves nothing: no request function, no POST, no pageMotion, no route, no storage, no timer, no eval; its mark is written as text in a span',
  !/(^|[^A-Za-z_])(fetch|serverFetch|api|pageMotion|jobCall|XMLHttpRequest|setTimeout|setInterval|eval)\s*\(/.test(sectCode) && !/\/api\//.test(sectCode) && !/method: 'POST'/.test(sectCode) && !/localStorage|sessionStorage|writeFile|innerHTML|insertAdjacentHTML/.test(sectCode)
  && /return `<span class="\$\{cls\}" data-reach-board="\$\{r\.state\}" title="\$\{esc\(reachBoardWhy\(r, c\)\)\}">\$\{esc\(reachBoardShort\(r\)\)\}<\/span>`;/.test(sectCode));
report('the section writes nothing of the page: no assignment to the job, the origin, the panel, the marks, a feeder or the calibration (it reads them); its only assignments are its own locals',
  (() => { const bad = [...sectCode.matchAll(/(?<![\w$.])(boardOrigin|components|panel|fiducials|fidResult|REACH|calibData|machineState|jobName|JOB|selectedIdx)\b(?:\.[\w$]+)*\s*=(?![=>])/g)].map(m => m[0]); return bad.length === 0 ? true : bad.join(','); })() === true);
const sectFlat = sect.replace(/\n\/\/ ?/g, ' ');
report('the section restates that a mark is a PREDICTION and not a clearance, names the residuals (single-channel E-stop that needs a person and the only stop known to reach all three controllers, EDM, guard interlock, racking, vendor boards, 106r) and says it is not a safety function',
  /PREDICTION, never a clearance/.test(sectFlat) && /not a safety function/i.test(sectFlat) && /E-stop is single-channel and needs a person/.test(sectFlat) && /only stop known to reach all three controllers/.test(sectFlat) && /external device monitoring \(EDM\)/.test(sectFlat) && /no guard interlock/.test(sectFlat) && /racking undetected/.test(sectFlat) && /vendor boards acknowledge nothing/.test(sectFlat) && /106r/.test(sectFlat));
// the table
const thAt = html.indexOf('>گانتری روی برد</th>');
// (the route test card's own table, drawn by the page's script, has a column of the same name: the static markup, before the script, is the placement table's)
const staticHtml = html.slice(0, html.indexOf('<script'));
report('the placement table\'s markup has the column «گانتری روی برد» exactly once', once(staticHtml, '>گانتری روی برد</th>') && thAt > 0 && thAt < staticHtml.length);
report('... as the header cell right after «نازل» (which follows «فیدر») and right before the empty header of the delete column, in that order and nothing between them',
  /<th>فیدر<\/th>\s*<th>نازل<\/th>\s*<th title="[^"]*">گانتری روی برد<\/th>\s*<th><\/th>\s*<\/tr>/.test(staticHtml));
const headTitle = (/<th title="([^"]*)">گانتری روی برد<\/th>/.exec(html) || [0, ''])[1];
report('... the column title says: from the board origin, top_link and the nozzle offset against the soft limits; not measured and not a permission to move', headTitle.includes('پیش‌بینی') && headTitle.includes('top_link') && headTitle.includes('حدهای نرم') && headTitle.includes('نه اندازه‌گیری و نه مجوز حرکت'));
const tableHtml = html.slice(html.indexOf('id="pnpTableBody"') - 2500, html.indexOf('id="pnpTableBody"') + 400);
report('the table has 11 columns and both rows that span it (the empty table in the page and the one the table redraws) say colspan 11', (tableHtml.match(/<th[ >]/g) || []).length === 11 && count(code, 'colspan="11" style="text-align:center;padding:30px;color:var(--dim)">هنوز قطعه‌ای وارد نشده است.') === 1 && count(html, 'colspan="11" style="text-align:center;padding:30px;color:var(--dim)">') === 2 && !/colspan="10" style="text-align:center;padding:30px/.test(html));
report('each row\'s cell for it is the mark and nothing else: a td holding reachBoardBadge(c), right after the nozzle cell (the pair mark), with no button, no onclick, no input', /<td><select class="fi" onchange="assignFeederNozzle\(\$\{idx\}, 'nozzle', this\.value\)">\$\{nozzleOptions\(c\.nozzle, c\.feeder\)\}<\/select>\$\{reachBadge\(c\)\}<\/td>\s*\n\s*<td style="white-space:nowrap;font-size:11\.5px">\$\{reachBoardBadge\(c\)\}<\/td>/.test(code));
report('its styles exist next to the pair mark\'s (reach-na grey, reach-unk amber, reach-ok the page\'s plain text colour), and the mark uses reach-ok for «reaches» (NOT the green of tpv-ok: green is what the page paints for a thing that was checked, and this is a prediction) and tpv-bad for «outside»',
  html.includes('.reach-na { color: var(--dim); }') && html.includes('.reach-unk { color: var(--warn); }') && html.includes('.reach-ok { color: var(--text); }') && /r\.state === 'ok' \? 'reach-ok' : r\.state === 'no' \? 'tpv-bad'/.test(sectCode) && !/'tpv-ok'/.test(sectCode));
report('the job summary adds the count of parts that are out of the gantry\'s reach on the board, naming the column', /reachBoardOutCount\(\)/.test(code) && code.includes('قطعه روی برد بیرون از حد گانتری است (ستون «گانتری روی برد»)'));

// ============================== the page and its fake server ==============================
function baseStatus() {
  return {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100.5, y: 50.25, datum_id: 'D1', datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, z_belief: { nozzles: [] }, r_steps: {}, rotations: {}, nozzle_count: 8,
    limits: { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20, y_max_safe_mm: 500 }, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 }, motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: null, bcam_xx: null }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
}
const escText = v => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
const textOf = m => String(m).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const allPages = [];
async function bootPage() {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const rules = [];
  const confirms = [];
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
    if (i >= 0) out = rules[i].reply(r);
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
    confirm: m => { confirms.push(String(m)); return true; }, alert() {}, prompt: () => null,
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
  return {
    requests, errors, rules, clock, settle, advance, document, confirms, status, runStatus,
    page: expr => vm.runInContext(expr, ctx),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    markup: id => String(document.getElementById(id).innerHTML),
    text: id => String(document.getElementById(id).textContent),
  };
}

// ---- the data the fake server holds. Nozzle offsets in X from nozzle 1 (the factory table's pitch), the top camera 10 mm and 20 mm from nozzle 1, soft limits 20..660 and 20..500.
const OFF_X = [0, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8];
const OFF_Y = [0, 0, 0, 0, 0.35, 0, 0, 0];   // nozzle 5 is off in Y too, so that a Y offset that is dropped shows
const TOP = { x: 10, y: 20 };
const LIM = { x_min: 20, x_max: 660, y_min: 20, y_max: 500 };
const calOf = (over = {}) => {
  const c = {
    offset_frame: 'nozzle_1', top_link: { x_mm: TOP.x, y_mm: TOP.y, source: 'imprint, top camera' },
    nozzles: Object.fromEntries(OFF_X.map((x, i) => [String(i + 1), { id: i + 1, letter: 'ABCDEFGH'[i], offset_x_mm: x, offset_y_mm: OFF_Y[i], calibrated: i < 2, offset_source: i < 2 ? 'bottom camera' : 'factory seed' }])),
  };
  return Object.assign(c, over);
};
const feedersView = () => ({ file: 'cycle.json', cycle: {}, board: {}, nozzle_count: 8, feeders: { feeder_count: 80, feeders: Object.fromEntries(Array.from({ length: 80 }, (_, i) => [String(i + 1), { x_mm: 300, y_mm: 200, datum_id: 'D1' }])) } });
process.setMaxListeners(100);
async function fresh(opts = {}) {
  const h = await bootPage();
  allPages.push(h);
  h.cal = opts.cal === undefined ? calOf() : opts.cal;
  const reply = v => (v && v.throws ? v : { body: clone(v) });
  h.rules.push({ match: r => r.path === '/api/calibration/get', reply: () => reply(h.cal) });
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => reply(feedersView()) });
  const before = h.requests.length;
  if (opts.read !== false) await h.page('reachEnsure(true)');
  h.ensureReads = h.requests.slice(before).filter(r => r.method === 'GET').map(r => r.path);   // what the REACH block's own forced read asked for
  return h;
}
const PANEL1 = { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] };
const P = (ref, x, y, nozzle, extra) => Object.assign({ ref, val: '', pkg: 'R0603', x, y, rot: 0, side: 'top', skip: false, feeder: 20, nozzle, verified: false }, extra || {});
function setJob(h, spec) {
  h.page(`components = ${JSON.stringify(spec.components)}; boardOrigin = ${JSON.stringify(spec.origin === undefined ? { x: 100, y: 100 } : spec.origin)}; panel = ${JSON.stringify(spec.panel || PANEL1)}; fidResult = ${JSON.stringify(spec.fid || null)}; selectedIdx = -1;`);
  h.el('flipX').checked = !!spec.flipX;
  h.el('flipY').checked = !!spec.flipY;
  h.page('renderPlacementTable()');
}
const verdict = (h, ref) => clone(h.page(`reachPartVerdict(components.find(c => c.ref === ${JSON.stringify(ref)}))`));
const geo = (h, ref, k) => clone(h.page(`reachBoardGeometry(components.find(c => c.ref === ${JSON.stringify(ref)}), ${k})`));
const rowOf = (h, ref) => (h.markup('pnpTableBody').split('</tr>').find(r => r.includes(`<b>${ref}</b>`)) || '');
const reachCell = (h, ref) => { const m = /<td style="white-space:nowrap;font-size:11\.5px">([\s\S]*?)<\/td>/.exec(rowOf(h, ref)); return m ? m[1] : ''; };
const shortOf = (h, ref) => textOf(reachCell(h, ref)).trim();
const titleOf = (h, ref) => { const m = /title="([^"]*)"/.exec(reachCell(h, ref)); return m ? textOf(m[1]) : ''; };
const stateOf = (h, ref) => { const m = /data-reach-board="([a-z]+)"/.exec(reachCell(h, ref)); return m ? m[1] : ''; };
const shown = [];
const note = (tag, t) => { if (typeof t === 'string' && t !== '') shown.push([tag, t]); };

// ---- the ORACLE: the server's arithmetic in exact decimals (integers of a millionth of a millimetre), with nothing of the page in it
const U = v => { const s = Number(v).toFixed(6); const neg = s[0] === '-'; const d = BigInt(s.replace('-', '').replace('.', '')); return neg ? -d : d; };   // mm -> 1e-6 mm, exact for what has at most 6 decimals
const r3 = u => { const a = u < 0n ? -u : u; let q = a / 1000n; const r = a % 1000n; if (r > 500n || (r === 500n && q % 2n === 1n)) q += 1n; return u < 0n ? -q : q; };   // 1e-6 -> 1e-3 mm, half to EVEN
const L3 = v => BigInt(Math.round(v * 1000));
function oracle(Pt, top, off, lim) {
  const gx = r3(U(Pt.x) - U(top.x) - U(off.x)), gy = r3(U(Pt.y) - U(top.y) - U(off.y));
  const v = [];
  if (gx < L3(lim.x_min)) v.push({ axis: 'X', side: 'min', short: Number(L3(lim.x_min) - gx) / 1000 });
  if (gx > L3(lim.x_max)) v.push({ axis: 'X', side: 'max', short: Number(gx - L3(lim.x_max)) / 1000 });
  if (gy < L3(lim.y_min)) v.push({ axis: 'Y', side: 'min', short: Number(L3(lim.y_min) - gy) / 1000 });
  if (gy > L3(lim.y_max)) v.push({ axis: 'Y', side: 'max', short: Number(gy - L3(lim.y_max)) / 1000 });
  return { state: v.length ? 'no' : 'ok', gx: Number(gx) / 1000, gy: Number(gy) / 1000, v };
}
const offOf = n => ({ x: OFF_X[n - 1], y: OFF_Y[n - 1] });
const planPoints = h => {
  const b = clone(h.page("buildRunPlan({ mode: 'air', batch: 1, run_uid: 'b3a9f1c2-5d4e-4f7a-9c1b-0e2d3f4a5b6c' })"));
  if (!b.ok) throw new Error('the job does not build a plan: ' + b.problems.join(' | '));
  return b.plan.placements;
};
// the page's verdict for (ref, k) against the oracle on the point the run plan sends
function parity(h, label) {
  const bad = [];
  let no = 0, ok = 0;
  for (const p of planPoints(h)) {
    const o = oracle({ x: p.x_mm, y: p.y_mm }, TOP, offOf(p.nozzle), LIM);
    const g = geo(h, p.ref, p.board_k);
    if (o.state === 'no') no++; else ok++;
    const pv = g.violations.map(v => ({ axis: v.axis, side: v.side, short: v.short }));
    if (g.state !== o.state || g.gx !== o.gx || g.gy !== o.gy || !same(pv, o.v) || g.mx !== p.x_mm || g.my !== p.y_mm) bad.push(`${p.ref}@${p.board_k}: page ${g.state} G=(${g.gx},${g.gy}) P=(${g.mx},${g.my}) ${JSON.stringify(pv)} / oracle ${o.state} G=(${o.gx},${o.gy}) P=(${p.x_mm},${p.y_mm}) ${JSON.stringify(o.v)}`);
  }
  return { bad, no, ok };
}

// ============================== 1. the edges of the soft limits, nozzle by nozzle ==============================
{
  const h = await fresh();
  report('the page boots without an error and the REACH block\'s own forced read asked for exactly two things, the calibration file and the taught pockets, as GETs',
    h.errors.length === 0 && h.ensureReads.length === 2 && h.ensureReads.includes('/api/calibration/get') && h.ensureReads.includes('/api/cycle/data'), h.errors.map(e => String(e && e.message)).join(' | ') + ' ' + h.ensureReads.join(','));
  const OX = 100, OY = 100;
  const comps = [], expect = {};
  // a part on each of the four limits, for four nozzles: exactly on (reachable), 0.4 µm inside the rounding (reachable: the run plan rounds the point to the micron first, then G is rounded to the micron), 0.6 µm past it
  // (one micron short: not reachable), a whole micron past it, and 25 mm past it
  const edges = [
    ['xmin', n => ({ x: 20 + TOP.x + offOf(n).x - OX, y: 100, axis: 'X', side: 'min', dir: -1, cx: true })],
    ['xmax', n => ({ x: 660 + TOP.x + offOf(n).x - OX, y: 100, axis: 'X', side: 'max', dir: 1, cx: true })],
    ['ymin', n => ({ x: 200, y: 20 + TOP.y + offOf(n).y - OY, axis: 'Y', side: 'min', dir: -1, cx: false })],
    ['ymax', n => ({ x: 200, y: 500 + TOP.y + offOf(n).y - OY, axis: 'Y', side: 'max', dir: 1, cx: false })],
  ];
  const dec = v => Math.round(v * 1e6) / 1e6;
  for (const n of [1, 2, 5, 8]) for (const [name, f] of edges) {
    const e = f(n);
    const at = (d, tag, ok, short) => {
      const ref = `N${n}_${name}_${tag}`;
      comps.push(P(ref, dec(e.x + (e.cx ? e.dir * d : 0)), dec(e.y + (e.cx ? 0 : e.dir * d)), n));
      expect[ref] = { state: ok ? 'ok' : 'no', axis: e.axis, side: e.side, short };
    };
    at(0, 'on', true, 0);
    at(0.0004, 'in04', true, 0);
    at(0.0006, 'out06', false, 0.001);
    at(0.001, 'out1', false, 0.001);
    at(25, 'far', false, 25);
  }
  setJob(h, { components: comps });
  const bad = [];
  for (const c of comps) {
    const v = verdict(h, c.ref), x = expect[c.ref];
    const g = v.per[0];
    const okShape = v.state === x.state && (x.state === 'ok' ? v.violations === undefined && g.violations.length === 0 : (v.v.axis === x.axis && v.v.side === x.side && v.v.short === x.short && g.violations.length === 1));
    if (!okShape) bad.push(`${c.ref}: ${v.state} ${JSON.stringify(v.v || null)} wanted ${JSON.stringify(x)}`);
  }
  report(`${comps.length} parts on and around the four limits for nozzles 1, 2, 5 and 8 (nozzle 5 has a Y offset): exactly on a limit is reachable, 0.4 µm past it rounds back onto it and is reachable, 0.6 µm, 1 µm and 25 mm past it are not, each naming the axis, the side and the shortfall`, bad.length === 0, bad.slice(0, 4).join(' | '));
  const bad2 = [];
  for (const p of planPoints(h)) {
    const o = oracle({ x: p.x_mm, y: p.y_mm }, TOP, offOf(p.nozzle), LIM);
    const v = verdict(h, p.ref);
    if (v.state !== o.state || v.per[0].gx !== o.gx || v.per[0].gy !== o.gy) bad2.push(`${p.ref}: ${v.state} (${v.per[0].gx},${v.per[0].gy}) / oracle ${o.state} (${o.gx},${o.gy})`);
  }
  report('... and every one of them agrees with the oracle (the server\'s arithmetic in exact decimals) on the very point the page\'s own run plan sends for it: the state, and both coordinates of G, to the micron', bad2.length === 0, bad2.slice(0, 4).join(' | '));
  report('... the table shows the same for each row (data-reach-board ok / no) and the job summary counts the parts that are out', comps.every(c => stateOf(h, c.ref) === expect[c.ref].state) && h.text('jobSummary').includes(`⛔ ${comps.filter(c => expect[c.ref].state === 'no').length} قطعه روی برد بیرون از حد گانتری است`), h.text('jobSummary'));
  const x1 = verdict(h, 'N1_xmin_out1');
  report('the short text of a part one micron past the low X limit is «⛔ بیرون از حد X پایین: ۰٫۰۰۱ mm», and of one 25 mm past the high Y limit «⛔ بیرون از حد Y بالا: ۲۵ mm»', shortOf(h, 'N1_xmin_out1') === '⛔ بیرون از حد X پایین: ۰٫۰۰۱ mm' && shortOf(h, 'N8_ymax_far') === '⛔ بیرون از حد Y بالا: ۲۵ mm', shortOf(h, 'N1_xmin_out1') + ' / ' + shortOf(h, 'N8_ymax_far'));
  report('a reachable part says «✓ می‌رسد (پیش‌بینی)» in the cell itself, not only in a tooltip (and «· آفست کارخانه» after it for a nozzle whose offset is the factory seed: nozzle 5, not nozzle 1 or 2)', shortOf(h, 'N1_xmin_on') === '✓ می‌رسد (پیش‌بینی)' && shortOf(h, 'N2_xmax_on') === '✓ می‌رسد (پیش‌بینی)' && shortOf(h, 'N5_ymin_on') === '✓ می‌رسد (پیش‌بینی) · آفست کارخانه' && shortOf(h, 'N8_xmin_on') === '✓ می‌رسد (پیش‌بینی) · آفست کارخانه', [shortOf(h, 'N1_xmin_on'), shortOf(h, 'N5_ymin_on')].join(' / '));
  report('... and its cell is NOT painted green (class reach-ok, never tpv-ok), while an outside part keeps tpv-bad and a part that cannot be judged keeps reach-unk',
    reachCell(h, 'N1_xmin_on').includes('class="reach-ok"') && !reachCell(h, 'N1_xmin_on').includes('tpv-ok') && reachCell(h, 'N1_xmin_out1').includes('class="tpv-bad"'));
  report('nozzle 5\'s Y offset (0.35) is in the arithmetic: its low Y edge part sits at y = 20 + 20 + 0.35 - 100 = -59.65 and is reachable, and 1 µm lower it is not', verdict(h, 'N5_ymin_on').state === 'ok' && verdict(h, 'N5_ymin_out1').state === 'no' && geo(h, 'N5_ymin_on', 0).gy === 20 && geo(h, 'N5_ymin_on', 0).my === 40.35);
  for (const c of comps.slice(0, 6)) { note('edge short ' + c.ref, shortOf(h, c.ref)); note('edge title ' + c.ref, titleOf(h, c.ref)); }
  h.off();
}

// ============================== 2. a board near each edge, part by part ==============================
{
  const h = await fresh();
  const boards = [
    ['near the low X edge (nozzle 3, origin 45): G.x = x - 9.2, so parts at 0, 10 and 20 are 29.2, 19.2 and 9.2 mm short; 30 and 40 reach', { origin: { x: 45, y: 100 }, parts: [[0, 0], [10, 0], [20, 0], [30, 0], [40, 0]], n: 3 }, [['no', 'X', 'min', 29.2], ['no', 'X', 'min', 19.2], ['no', 'X', 'min', 9.2], ['ok'], ['ok']]],
    ['near the high X edge (nozzle 1, origin 600): G.x = 590 + x, so 50, 60 and 70 reach (70 exactly on 660), 80 and 90 are 10 and 20 mm over', { origin: { x: 600, y: 100 }, parts: [[50, 0], [60, 0], [70, 0], [80, 0], [90, 0]], n: 1 }, [['ok'], ['ok'], ['ok'], ['no', 'X', 'max', 10], ['no', 'X', 'max', 20]]],
    ['near the low Y edge (nozzle 2, origin y 30): G.y = 10 + y, so parts at 0 and 5 are 10 and 5 mm short, 10 is exactly on 20, 15 and 20 reach', { origin: { x: 200, y: 30 }, parts: [[0, 0], [0, 5], [0, 10], [0, 15], [0, 20]], n: 2 }, [['no', 'Y', 'min', 10], ['no', 'Y', 'min', 5], ['ok'], ['ok'], ['ok']]],
    ['near the high Y edge (nozzle 8, origin y 480): G.y = 460 + y, so 20 and 40 reach (40 exactly on 500), 41 is 1 mm over and 60 is 20 mm over', { origin: { x: 300, y: 480 }, parts: [[0, 20], [0, 40], [0, 41], [0, 60]], n: 8 }, [['ok'], ['ok'], ['no', 'Y', 'max', 1], ['no', 'Y', 'max', 20]]],
  ];
  for (const [name, b, want] of boards) {
    const comps = b.parts.map(([x, y], i) => P(`B${i + 1}`, x, y, b.n));
    setJob(h, { components: comps, origin: b.origin });
    const got = comps.map(c => { const v = verdict(h, c.ref); return v.state === 'ok' ? ['ok'] : ['no', v.v.axis, v.v.side, v.v.short]; });
    report('a board ' + name, same(got, want), JSON.stringify(got));
    const pb = parity(h, name);
    report('... and each part agrees with the oracle on the run plan\'s own point', pb.bad.length === 0, pb.bad.slice(0, 3).join(' | '));
    comps.forEach(c => note('board near edge ' + c.ref, shortOf(h, c.ref)));
  }
  // both axes out at once: the mark names the worse one, the title says both
  setJob(h, { components: [P('C1', -80, -90, 1), P('C2', -80, -60.5, 1)], origin: { x: 100, y: 100 } });
  const c1 = verdict(h, 'C1'), c2 = verdict(h, 'C2');
  report('a part past a corner is out on both axes: the verdict carries both violations, names the larger shortfall in the short text (Y by 30 against X by 10), and the title has both clauses', c1.state === 'no' && c1.worst.violations.length === 2 && c1.v.axis === 'Y' && c1.v.short === 30 && shortOf(h, 'C1') === '⛔ بیرون از حد Y پایین: ۳۰ mm' && titleOf(h, 'C1').includes('X باید') && titleOf(h, 'C1').includes('Y باید'), JSON.stringify([c1.state, c1.v, c1.worst && c1.worst.violations.length]));
  report('... and where X is the worse one (X by 10, Y by 0.5) the short text names X, and the verdict still carries BOTH violations with their own shortfalls (the worst-violation pick is by shortfall, not by axis order)',
    c2.state === 'no' && c2.v.axis === 'X' && c2.v.side === 'min' && c2.v.short === 10 && c2.worst.violations.length === 2 && c2.worst.violations.some(v => v.axis === 'Y' && v.side === 'min' && v.short === 0.5) && shortOf(h, 'C2') === '⛔ بیرون از حد X پایین: ۱۰ mm' && titleOf(h, 'C2').includes('Y باید'), JSON.stringify([c2.state, c2.v, c2.worst && c2.worst.violations]));
  report('the table\'s summary counts a part once however many ways it is out', h.text('jobSummary').includes('⛔ 2 قطعه روی برد بیرون از حد گانتری است'), h.text('jobSummary'));
  h.off();
}

// a panel of exactly TWO boards (the list of boards in the mark is for two as well as for more: `boards > 1`)
{
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)], panel: { cols: 2, rows: 1, pitch_x: 700, pitch_y: 0, skip: [] } });
  const v = verdict(h, 'A1');
  report('over a panel of two boards 700 mm apart the part that reaches on board 1 and is past the high X limit on board 2 is «no», and the mark names BOARD 2 (G.x = 100 + 700 + 10 - 10 = 800, 140 mm over 660)',
    v.state === 'no' && v.boards === 2 && v.out.length === 1 && v.out[0].k === 1 && shortOf(h, 'A1') === '⛔ بیرون از حد X بالا: ۱۴۰ mm (برد ۲)' && titleOf(h, 'A1').includes('روی برد ۲ از ۲ برد پنل'), shortOf(h, 'A1') + ' / ' + titleOf(h, 'A1').slice(0, 120));
  h.page('panel.skip = [1]; renderPlacementTable();');
  report('... with board 2 left out of the panel only board 1 is judged: the part reaches, and the mark carries no board list (one board is placed)', stateOf(h, 'A1') === 'ok' && shortOf(h, 'A1') === '✓ می‌رسد (پیش‌بینی)' && !shortOf(h, 'A1').includes('برد'), shortOf(h, 'A1'));
  h.off();
}

// ============================== 3. flips, panel copies, the fiducial correction, and a plan's own points ==============================
{
  const h = await fresh();
  // the flips: P = origin + sign * (board + panel offset), per axis
  setJob(h, { components: [P('F1', 20, 20, 1)], origin: { x: 100, y: 100 }, flipX: true, flipY: true });
  const g = geo(h, 'F1', 0);
  report('with both axes flipped the part\'s machine point is origin minus board (100 - 20, 100 - 20), and the mark follows the checkbox\'s own handler: unflipping it moves the point to 120, 120 and the table is redrawn with it',
    g.mx === 80 && g.my === 80 && (h.el('flipX').checked = false, h.el('flipY').checked = false, h.page('onFlipChange()'), geo(h, 'F1', 0).mx === 120 && geo(h, 'F1', 0).my === 120 && /data-reach-board="ok"/.test(rowOf(h, 'F1'))));
  // a flip that throws the part out: the same part, flipped, past the low X limit
  setJob(h, { components: [P('F2', 60, 20, 1)], origin: { x: 60, y: 100 }, flipX: false });
  const before = stateOf(h, 'F2');
  h.el('flipX').checked = true;
  h.page('onFlipChange()');
  report('flipping the board\'s X turns a part that reaches (G.x = 110) into one that does not (G.x = 60 - 60 - 10 = -10: 30 mm short of 20), and the redrawn row says so', before === 'ok' && stateOf(h, 'F2') === 'no' && verdict(h, 'F2').v.short === 30 && geo(h, 'F2', 0).gx === -10);
  h.el('flipX').checked = false;

  // the panel: the same part on every board that is placed
  const panel = { cols: 2, rows: 2, pitch_x: 300, pitch_y: 200, skip: [] };
  const part = [P('K1', 200, 250, 1), P('K2', 10, 10, 1), P('K3', 280, 50, 1)];
  setJob(h, { components: part, origin: { x: 100, y: 100 }, panel });
  const v1 = verdict(h, 'K1'), v2 = verdict(h, 'K2'), v3 = verdict(h, 'K3');
  report('over a panel of four boards (pitch 300 and 200) a part is judged on every board: K1 (y 250) is fine on the first row of boards and 30 mm over the high Y limit on the second row, so it is out on boards 3 and 4; K2 reaches on all four; K3 (x 280) is 10 mm over the high X limit on boards 2 and 4',
    v1.state === 'no' && same(v1.out.map(g => g.k), [2, 3]) && v1.boards === 4 && v1.v.short === 30 && v2.state === 'ok' && v2.boards === 4 && v3.state === 'no' && same(v3.out.map(g => g.k), [1, 3]) && v3.v.axis === 'X' && v3.v.short === 10 && v1.per.length === 4, JSON.stringify([v1.out && v1.out.map(g => g.k), v3.out && v3.out.map(g => g.k)]));
  report('... the mark names the boards it is out on, one-based, and the title says how many of the panel (برد ۳، ۴ / «از ۴ برد پنل»)', shortOf(h, 'K1') === '⛔ بیرون از حد Y بالا: ۳۰ mm (برد ۳، ۴)' && titleOf(h, 'K1').includes('روی برد ۳، ۴ از ۴ برد پنل') && shortOf(h, 'K3').endsWith('(برد ۲، ۴)') && !shortOf(h, 'K2').includes('برد'), shortOf(h, 'K1') + ' // ' + titleOf(h, 'K1').slice(0, 80));
  report('... a part that reaches on every board says so for the whole panel in its title (روی هر ۴ برد پنل)', titleOf(h, 'K2').includes('روی هر ۴ برد پنل') && titleOf(h, 'K2').includes('می‌رسد'));
  const pb = parity(h, 'panel');
  report('... every part on every board agrees with the oracle on the run plan\'s own points (12 placements)', pb.bad.length === 0 && pb.no + pb.ok === 12, pb.bad.slice(0, 3).join(' | ') + ' ' + (pb.no + pb.ok));
  // boards left out of the panel are not judged
  h.page('panel.skip = [2, 3]; renderPlacementTable();');
  report('boards the operator left out (3 and 4) are not judged: K1 now reaches on the two boards that are placed, and its title says «روی هر ۲ برد پنل»', verdict(h, 'K1').state === 'ok' && verdict(h, 'K1').boards === 2 && titleOf(h, 'K1').includes('روی هر ۲ برد پنل'));
  h.page('panel.skip = [0, 1, 2, 3]; renderPlacementTable();');
  const none = verdict(h, 'K1');
  report('with every board left out nothing can be judged: «unknown», the reason «برد فعالی نیست», not reachable and not out', none.state === 'unknown' && none.code === 'no_copy' && shortOf(h, 'K1') === '؟ نامعلوم: برد فعالی نیست' && stateOf(h, 'K1') === 'unknown' && h.text('jobSummary').indexOf('روی برد بیرون') < 0);
  h.page('panel.skip = []; renderPlacementTable();');
  // changing the panel through the page's own setter redraws the marks
  h.page("setPanel(1, 1, 0, 0)");
  report('changing the panel through the page\'s own setter (back to one board) redraws the table: K1 and K3 are judged on that one board only, and both reach there (the boards 3 and 4 and the second column are gone)', verdict(h, 'K1').boards === 1 && verdict(h, 'K1').state === 'ok' && verdict(h, 'K3').boards === 1 && verdict(h, 'K3').state === 'ok' && stateOf(h, 'K1') === 'ok' && stateOf(h, 'K3') === 'ok' && !shortOf(h, 'K3').includes('برد'));

  // the WORST board names the mark: a part out on two boards by different amounts says the larger shortfall, and names both boards
  setJob(h, { components: [P('W1', 280, 50, 1)], origin: { x: 100, y: 100 }, panel: { cols: 3, rows: 1, pitch_x: 300, pitch_y: 0, skip: [] } });
  const vw = verdict(h, 'W1');
  report('over a panel of three boards in a row (pitch 300) a part at x 280 is inside the travel on board 1, 10 mm over the high X limit on board 2 and 310 mm over it on board 3: the verdict is «no», its worst violation is the 310 on board 3, and both boards it is out on are named',
    vw.state === 'no' && same(vw.out.map(g => g.k), [1, 2]) && vw.v.axis === 'X' && vw.v.side === 'max' && vw.v.short === 310 && vw.worst.k === 2 && vw.boards === 3, JSON.stringify([vw.state, vw.out && vw.out.map(g => [g.k, g.maxShort]), vw.v]));
  report('... and the mark says the 310 (the worst), not the 10', shortOf(h, 'W1') === '⛔ بیرون از حد X بالا: ۳۱۰ mm (برد ۲، ۳)', shortOf(h, 'W1'));

  // a rigid correction from the fiducials moves the point, and the mark follows it
  const t = { nx: 100, ny: 100, px: 99.99, py: 100, cos: 1, sin: 0, theta_deg: 0, shift: 0.01 };
  setJob(h, { components: [P('M1', -70, 0, 1)], origin: { x: 100, y: 100 } });
  const noFid = verdict(h, 'M1');
  setJob(h, { components: [P('M1', -70, 0, 1)], origin: { x: 100, y: 100 }, fid: { mode: 'panel', at: 'x', datum_id: 'D1', per: { '*': t } } });
  const withFid = verdict(h, 'M1');
  report('a part exactly on the low X limit (G.x = 20) reaches without a fiducial correction and, once the marks have been read and the board is found 0.01 mm to the left, is 0.01 mm short; the mark and the title say which (بدون اصلاح مارک / با اصلاح مارک)',
    noFid.state === 'ok' && withFid.state === 'no' && withFid.v.short === 0.01 && geo(h, 'M1', 0).gx === 19.99 && titleOf(h, 'M1').includes('با اصلاح مارک') && !titleOf(h, 'M1').includes('بدون اصلاح مارک'));
  setJob(h, { components: [P('M1', -70, 0, 1)], origin: { x: 100, y: 100 } });
  report('and the title of the same part with no correction says «بدون اصلاح مارک»', titleOf(h, 'M1').includes('بدون اصلاح مارک') && !titleOf(h, 'M1').includes('با اصلاح مارک'));

  // the big one: a panel of four boards, both axes flipped, each board with its own correction (mode each), thirty parts of every nozzle spread over and past the travel
  let seed = 12345;
  const rnd = () => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed / 0x7fffffff; };
  const parts = Array.from({ length: 30 }, (_, i) => P(`Q${i + 1}`, Math.round((rnd() * 330 - 40) * 10000) / 10000, Math.round((rnd() * 360 - 60) * 1000) / 1000, (i % 8) + 1, { feeder: 20 }));
  const th = 0.4 * Math.PI / 180;
  const per = {};
  for (let k = 0; k < 4; k++) per[k] = { nx: 430 - (k % 2) * 130, ny: 380 - Math.floor(k / 2) * 110, px: 430.2 - (k % 2) * 130, py: 379.9 - Math.floor(k / 2) * 110, cos: Math.cos(th), sin: Math.sin(th), theta_deg: 0.4, shift: 0.22 };
  setJob(h, { components: parts, origin: { x: 430, y: 380 }, panel: { cols: 2, rows: 2, pitch_x: 130, pitch_y: 110, skip: [] }, flipX: true, flipY: true, fid: { mode: 'each', at: 'x', datum_id: 'D1', per } });
  const big = parity(h, 'big');
  report(`a panel of four boards with both axes flipped and a correction read for each board, thirty parts of all eight nozzles (${big.no + big.ok} placements: ${big.ok} reachable, ${big.no} not): the page's verdict on every one equals the oracle's, state, G and the shortfall per axis, on the very point the run plan sends (an arithmetic that dropped a flip, a pitch, a correction, an offset or the rounding fails here)`,
    big.bad.length === 0 && big.no >= 20 && big.ok >= 20 && big.no + big.ok === 120, big.bad.slice(0, 3).join(' | ') + ` no=${big.no} ok=${big.ok}`);
  const aggBad = [];
  const pts = planPoints(h);
  for (const c of parts) {
    const mine = pts.filter(p => p.ref === c.ref).map(p => oracle({ x: p.x_mm, y: p.y_mm }, TOP, offOf(p.nozzle), LIM));
    const want = mine.some(o => o.state === 'no') ? 'no' : 'ok';
    if (verdict(h, c.ref).state !== want || stateOf(h, c.ref) !== want) aggBad.push(c.ref);
  }
  report('... and the verdict for the part as a whole is «no» exactly when it is out on at least one board, for all thirty', aggBad.length === 0, aggBad.join(','));
  report('... the job summary counts exactly those parts', h.text('jobSummary').includes(`⛔ ${parts.filter(c => verdict(h, c.ref).state === 'no').length} قطعه روی برد بیرون از حد گانتری است`) && h.page('reachBoardOutCount()') === parts.filter(c => verdict(h, c.ref).state === 'no').length);
  h.off();
}

// ============================== 4. the page's rounding is the run plan's, and the tie rule is .NET's ==============================
{
  const h = await fresh({ read: false });
  const vals = [0, -0, 0.0004, -0.0004, 0.0005, -0.0005, 0.0015, -0.0015, 1.0005, 2.675, 29.9996, 29.9994, 19.9995, -19.9995, 1e-7, -1e-7, 123456.7895, -123456.7895, 0.1 + 0.2, 100 + -70.0006];
  for (let i = 0; i < 300; i++) vals.push(Math.round((Math.sin(i * 12.9898) * 43758.5453 % 1000) * 1e5) / 1e5);
  const bad = vals.filter(v => { const a = h.page(`reachPlanR3(${v})`), b = h.page(`rplR3(${v})`); return !Object.is(a, b); });
  report(`reachPlanR3 (kept in the REACH block so that it calls nothing of the run-plan block) equals the run plan's rplR3 on ${vals.length} values, half-up like Math.round, and never returns a negative zero`, bad.length === 0 && Object.is(h.page('reachPlanR3(-0.0004)'), 0) && Object.is(h.page('reachPlanR3(-0)'), 0), bad.slice(0, 4).join(','));
  // the plan rounds the machine point first and G second (the order the server gets the numbers in): a part 0.4 micron past the low X limit rounds ONTO it and reaches, one 0.6 micron past rounds to 1 micron past and does not
  const h3 = await fresh();
  setJob(h3, { components: [P('M4', -70.0004, 0, 1), P('M6', -70.0006, 0, 1)], origin: { x: 100, y: 100 } });
  const m4 = verdict(h3, 'M4'), m6 = verdict(h3, 'M6');
  report('the plan rounds the machine point first and G second: a part 0.4 micron past the low X limit rounds onto it and reaches (G.x = 20), one 0.6 micron past does not (short by 0.001 mm), and both agree with the oracle on the run plan\'s own point',
    m4.state === 'ok' && m4.per[0].gx === 20 && m6.state === 'no' && m6.v.axis === 'X' && m6.v.short === 0.001 && parity(h3, 'rounding').bad.length === 0, JSON.stringify([m4.state, m4.per && m4.per[0].gx, m6.state, m6.v]));
  h3.off();
  // the tie rule on G, with a top_link that makes G land on a half micron exactly (binary fractions: nothing here is a floating-point accident): half to EVEN, like .NET Math.Round(x, 3)
  const h2 = await fresh({ cal: calOf({ top_link: { x_mm: 10.0625, y_mm: 20.1875, source: 'imprint, top camera' } }) });
  setJob(h2, { components: [P('T1', 0, 0, 1), P('T2', 0.1, 0.1, 1)], origin: { x: 100, y: 100 } });
  const g1 = geo(h2, 'T1', 0);
  // G.x = 100 - 10.0625 - 0 = 89.9375 -> 89.938 (…937.5 goes to the even 938); G.y = 100 - 20.1875 = 79.8125 -> 79.812 (…812.5 goes to the even 812)
  const o1 = oracle({ x: 100, y: 100 }, { x: 10.0625, y: 20.1875 }, { x: 0, y: 0 }, LIM);
  report('a G that falls exactly between two microns is rounded to the EVEN one on both axes (89.9375 -> 89.938, 79.8125 -> 79.812), the page and the oracle alike', g1.gx === 89.938 && g1.gy === 79.812 && o1.gx === 89.938 && o1.gy === 79.812, JSON.stringify([g1.gx, g1.gy]));
  h2.off();
  // The same arithmetic, run by BOTH implementations on the same numbers: the page's reachCompute here, and cycle.ps1's own Get-RunGantryPoint (its text is cut out of the file and
  // executed by pwsh), over ties, negative values and 4-decimal offsets, compared exactly. It was a claim before («the page's rounding is the run plan's»), checked only against an
  // oracle written in this file; this is the server's own function. (pwsh 7 here; Windows PowerShell 5.1 on the machine is not checked.)
  const fnText = (/function Get-RunGantryPoint\([^)]*\) \{[\s\S]*?\n\}/.exec(cycleText) || [''])[0];
  const rnd = (() => { let s = 20261111; return () => { s = (s * 1103515245 + 12345) & 0x7fffffff; return s / 0x7fffffff; }; })();
  const q = v => Math.round(v * 1000) / 1000;
  const TOPS = [0, 10, 10.0005, 10.0625, 19.9995, 20.1875, 37.4995, 0.0005];
  const OFFS = [0, 0.35, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8, 0.0005, 0.0015, 0.0025, 0.0625, 0.1875];
  const vecs = [];
  for (let i = 0; i < 480; i++) vecs.push([q(rnd() * 1500 - 400), q(rnd() * 1000 - 300), TOPS[Math.floor(rnd() * TOPS.length)], TOPS[Math.floor(rnd() * TOPS.length)], OFFS[Math.floor(rnd() * OFFS.length)], OFFS[Math.floor(rnd() * OFFS.length)]]);
  // ties on purpose: a point that makes tx - top - off land on a half micron whose binary form is exact
  for (const tx of [100, 100.0005, 29.9995, 0, -0.0005, 0.0005, 0.0015]) for (const tp of [10.0625, 20.1875, 0.0625]) vecs.push([tx, tx, tp, tp, 0, 0]);
  const run = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', fnText + `
$in = $env:VECS | ConvertFrom-Json
$ci = [Globalization.CultureInfo]::InvariantCulture
foreach ($v in $in) {
  $p = Get-RunGantryPoint ([double]$v[0]) ([double]$v[1]) @{ x = [double]$v[2]; y = [double]$v[3] } @{ x = [double]$v[4]; y = [double]$v[5] }
  '{0} {1}' -f $p.x.ToString('R', $ci), $p.y.ToString('R', $ci)
}`], { encoding: 'utf8', env: { ...process.env, VECS: JSON.stringify(vecs) } });
  if (run.error || run.status !== 0 || !fnText) {
    console.log('NOT RUN page / Get-RunGantryPoint parity: pwsh could not be run here (' + (run.error ? run.error.message : 'exit ' + run.status) + (fnText ? '' : '; Get-RunGantryPoint not found in cycle.ps1') + '); it is NOT counted as passed');
    if (!fnText) report('Get-RunGantryPoint is found in cycle.ps1', false);
  } else {
    const lines = run.stdout.trim().split(/\r?\n/);
    const bad = [];
    vecs.forEach((v, i) => {
      const g = h.page(`reachCompute({ top: { x: ${v[2]}, y: ${v[3]} }, lim: { x_min: -1e9, x_max: 1e9, y_min: -1e9, y_max: 1e9 } }, { x: ${v[4]}, y: ${v[5]} }, { x: ${v[0]}, y: ${v[1]} })`);
      const [px, py] = (lines[i] || '').split(' ').map(Number);
      if (!(Object.is(g.gx === 0 ? 0 : g.gx, px === 0 ? 0 : px) && Object.is(g.gy === 0 ? 0 : g.gy, py === 0 ? 0 : py))) bad.push(`${JSON.stringify(v)}: page ${g.gx},${g.gy} pwsh ${lines[i]}`);
    });
    report(`the page's G (reachCompute) equals cycle.ps1's own Get-RunGantryPoint, run by pwsh, on ${vecs.length} points (random, half-micron ties, negative values, 4-decimal offsets), to the last bit`, lines.length === vecs.length && bad.length === 0, bad.slice(0, 3).join(' | ') || `${lines.length} lines`);
  }
  // H1 (2026-11-12): the same arithmetic against the ONE table the server's test (scripts/test_g_vectors.ps1, Get-RunGantryPoint / Invoke-NozzleGoTo / Invoke-TipPreview) and the Rust
  // planner (smt-planner/src/reach.rs, `cargo test -p smt-planner g_vectors`) are run against: scripts/fixtures/g_vectors.json. Its «run» columns are what Get-RunGantryPoint made of each
  // row (the micron-rounded G, half to even); the page's reachCompute must give them to the last bit. Its «go» columns (what the go-tip hands the gantry, NOT rounded) are the server's
  // own business: the page does not move a nozzle by this number, and the difference between the two is pinned by test_g_vectors.ps1, not here.
  const gv = JSON.parse(readFileSync(join(here, 'fixtures', 'g_vectors.json'), 'utf8').replace(/^\uFEFF/, ''));
  const rowsAll = Object.entries(gv.groups).flatMap(([g, rows]) => rows.map(r => ({ g, r })));
  const norm0 = v => (v === 0 ? 0 : v);
  const badGv = [];
  for (const { g, r } of rowsAll) {
    const c = h.page(`reachCompute({ top: { x: ${r[2]}, y: ${r[3]} }, lim: { x_min: -1e9, x_max: 1e9, y_min: -1e9, y_max: 1e9 } }, { x: ${r[4]}, y: ${r[5]} }, { x: ${r[0]}, y: ${r[1]} })`);
    if (!(Object.is(norm0(c.gx), norm0(r[6])) && Object.is(norm0(c.gy), norm0(r[7])))) badGv.push(`${g} ${JSON.stringify(r.slice(0, 6))}: page ${c.gx},${c.gy} table ${r[6]},${r[7]}`);
  }
  report(`the page's G (reachCompute) equals the shared table's run G (scripts/fixtures/g_vectors.json, what the server's Get-RunGantryPoint made of each row) on all ${rowsAll.length} rows, to the last bit`,
    gv.version === 1 && rowsAll.length >= 600 && Object.keys(gv.groups).join(',') === 'hand,ties,micron,random,edge,limit_edge' && badGv.length === 0, badGv.slice(0, 3).join(' | '));
  // the page rounds the way the table says: the largest distance between the page's G and the unrounded go target is under half a micron
  let maxGap = 0;
  for (const { r } of rowsAll) maxGap = Math.max(maxGap, Math.abs(r[6] - r[8]), Math.abs(r[7] - r[9]));
  report(`the table's run G and go target never differ by more than half a micron (the page's G is the rounded one; the largest gap on the table is ${maxGap.toPrecision(3)} mm)`, maxGap <= gv.max_sub_pulse_mm + 1e-9 && maxGap > 0.0004, String(maxGap));
  // The soft limits (group limit_edge: G at each of the four limits and a few tenths of a micron either side). The page rounds G to the micron and compares INCLUSIVELY, like the run's check, so its
  // verdict must be the RUN's verdict the server pinned for each row (the first of the three letters per row of limit_edge_pattern: run, go-tip, preview). The go-tip and the preview judge the
  // UNROUNDED target, so on the rows the pattern marks «run accepts, go-tip refuses» (a gantry point less than half a micron past a limit) the page says «reaches» where the go button would be
  // refused: pinned by test_g_vectors.ps1 and counted here, not changed.
  const lim = gv.soft_limits, pat = gv.limit_edge_pattern, leRows = gv.groups.limit_edge;
  const badLim = [];
  let pageAcceptsGoRefuses = 0, pageAccepts = 0;
  leRows.forEach((r, i) => {
    const c = h.page(`reachCompute({ top: { x: ${r[2]}, y: ${r[3]} }, lim: { x_min: ${lim.x_min}, x_max: ${lim.x_max}, y_min: ${lim.y_min}, y_max: ${lim.y_max} } }, { x: ${r[4]}, y: ${r[5]} }, { x: ${r[0]}, y: ${r[1]} })`);
    const accepted = c.violations.length === 0;
    if (accepted !== (pat[3 * i] === 'A')) badLim.push(`${JSON.stringify(r.slice(0, 6))}: page ${accepted ? 'accepts' : 'refuses'}, pattern ${pat.slice(3 * i, 3 * i + 3)}`);
    if (accepted) pageAccepts++;
    if (accepted && pat[3 * i + 1] === 'R') pageAcceptsGoRefuses++;
  });
  report(`the page's soft-limit verdict (reachCompute on the rounded G, limits inclusive) is the RUN's verdict the server pinned, on all ${leRows.length} limit_edge rows (${pageAccepts} accepted)`,
    leRows.length === 132 && pat.length === 3 * leRows.length && /^[AR]+$/.test(pat) && lim.x_min === 20 && lim.x_max === 660 && lim.y_min === 20 && lim.y_max === 500 && badLim.length === 0 && pageAccepts > 0 && pageAccepts < leRows.length, badLim.slice(0, 3).join(' | '));
  report(`... and it is NOT the go-tip's: on ${pageAcceptsGoRefuses} rows (the table records ${gv.limit_edge_split}) the page and the run accept a gantry point less than half a micron past a limit that the go-tip and the preview refuse`,
    pageAcceptsGoRefuses === gv.limit_edge_split && pageAcceptsGoRefuses >= 12);
  // reachCompute's limit comparison, in the page's own text: strict inequalities against the limit, so a G exactly ON a limit is inside (inclusive)
  const rcText = (/function reachCompute\(fr, o, p\) \{[\s\S]*?\n\}\n/.exec(html) || [''])[0];
  report('reachCompute compares the ROUNDED G against the limits with strict inequalities (a G exactly on a limit is inside), and the rounding is applied before the comparison', /if \(gx < L\.x_min\)/.test(rcText) && /if \(gx > L\.x_max\)/.test(rcText) && /if \(gy < L\.y_min\)/.test(rcText) && /if \(gy > L\.y_max\)/.test(rcText) && /const gx = reachRound3\(/.test(rcText) && rcText.indexOf('reachRound3') < rcText.indexOf('if (gx < L.x_min)'), rcText.slice(0, 120));
  h.off();
}

// ============================== 5. what the numbers cannot judge: unknown, with the reason, never reachable and never refused ==============================
{
  const comps = () => [P('U1', 50, 50, 3), P('U2', 60, 60, 1)];
  const cases = [
    ['no board origin', { cal: undefined, mk: h => setJob(h, { components: comps(), origin: null }), code: 'no_origin', want: 'مبدأ برد ثبت نشده است', short: '؟ نامعلوم: مبدأ برد نیست' }],
    ['the calibration not read yet', { read: false, mk: h => setJob(h, { components: comps() }), code: 'no_cal', want: 'فایل کالیبراسیون نازل هنوز از سرور خوانده نشده', short: '؟ نامعلوم: کالیبراسیون خوانده نشده' }],
    ['no top_link in the calibration', { cal: calOf({ top_link: undefined }), mk: h => setJob(h, { components: comps() }), code: 'no_top_link', want: 'top_link', short: '؟ نامعلوم: top_link نیست' }],
    ['a calibration still in the old frame', { cal: calOf({ offset_frame: 'top_camera_legacy' }), mk: h => setJob(h, { components: comps() }), code: 'old_frame', want: 'قاب قدیمی', short: '؟ نامعلوم: کالیبراسیون در قاب قدیمی' }],
    ['the soft limits not in the status', { mk: h => { h.page('machineState.limits = undefined'); setJob(h, { components: comps() }); }, code: 'no_limits', want: 'حدهای نرم', short: '؟ نامعلوم: حدهای نرم خوانده نشده' }],
    ['one soft limit of four missing', { mk: h => { h.page('machineState.limits = { x_min_safe_mm: 20, x_max_safe_mm: 660, y_min_safe_mm: 20 }'); setJob(h, { components: comps() }); }, code: 'no_limits', want: 'حدهای نرم', short: '؟ نامعلوم: حدهای نرم خوانده نشده' }],
    ['no offset for the nozzle (nozzle 3 not in the file)', { cal: (() => { const c = calOf(); delete c.nozzles['3']; return c; })(), mk: h => setJob(h, { components: comps() }), code: 'no_offset', want: 'آفست نازل ۳', short: '؟ نامعلوم: آفست نازل نیست', only: 'U1' }],
    ['a nozzle number past the head (9)', { mk: h => setJob(h, { components: [P('U1', 50, 50, 9)] }), code: 'no_offset', want: 'آفست نازل ۹', short: '؟ نامعلوم: آفست نازل نیست', only: 'U1' }],
    ['a coordinate that is not a number', { mk: h => setJob(h, { components: [P('U1', 'abc', 50, 1)] }), code: 'bad_point', want: 'مختصات قطعه عدد نیست', short: '؟ نامعلوم: مختصات قطعه نامعتبر', only: 'U1' }],
    ['a coordinate that is null (it would have been added as 0)', { mk: h => setJob(h, { components: [P('U1', null, 50, 1)] }), code: 'bad_point', want: 'مختصات قطعه عدد نیست', short: '؟ نامعلوم: مختصات قطعه نامعتبر', only: 'U1' }],
    ['a coordinate that is an empty string (it would have been added as 0)', { mk: h => setJob(h, { components: [P('U1', 5, '', 1)] }), code: 'bad_point', want: 'مختصات قطعه عدد نیست', short: '؟ نامعلوم: مختصات قطعه نامعتبر', only: 'U1' }],
    ['a coordinate that is a numeric STRING (it would have been joined to the origin as text)', { mk: h => setJob(h, { components: [P('U1', '12.5', 50, 1)] }), code: 'bad_point', want: 'مختصات قطعه عدد نیست', short: '؟ نامعلوم: مختصات قطعه نامعتبر', only: 'U1' }],
    ['a board origin with a coordinate that is not a number', { mk: h => setJob(h, { components: [P('U1', 5, 50, 1)], origin: { x: 'x', y: 100 } }), code: 'bad_point', want: 'مختصات قطعه عدد نیست', short: '؟ نامعلوم: مختصات قطعه نامعتبر', only: 'U1' }],
  ];
  for (const [name, c] of cases) {
    const h = await fresh({ cal: c.cal, read: c.read });
    c.mk(h);
    const refs = c.only ? [c.only] : ['U1', 'U2'];
    const vs = refs.map(r => verdict(h, r));
    report(`${name}: «unknown» with the code ${c.code} and the reason in Persian, never reachable and never out; the row says «؟ نامعلوم» with the reason in its title and in its own style (reach-unk), and the summary counts it as nothing`,
      vs.every(v => v.state === 'unknown' && v.code === c.code && v.why.includes(c.want)) && refs.every(r => stateOf(h, r) === 'unknown' && shortOf(h, r) === c.short && reachCell(h, r).includes('class="reach-unk"') && titleOf(h, r).includes(c.want)) && !h.text('jobSummary').includes('روی برد بیرون') && h.page('reachBoardOutCount()') === 0 && h.errors.length === 0,
      JSON.stringify(vs.map(v => [v.state, v.code])) + ' ' + refs.map(r => shortOf(h, r)).join(' / '));
    vs.forEach((v, i) => { note(name + ' why', v.why); note(name + ' short', shortOf(h, refs[i])); });
    h.off();
  }
  // the order of the reasons: no origin comes before anything else
  const h = await fresh({ cal: calOf({ top_link: undefined }), read: true });
  setJob(h, { components: comps(), origin: null });
  report('when several things are missing the first reason is the board origin (it is the operator\'s next step), then the calibration', verdict(h, 'U1').code === 'no_origin');
  // the old-frame calibration is said, not misread as a position
  const h2 = await fresh({ cal: calOf({ offset_frame: 'top_camera_legacy' }) });
  setJob(h2, { components: [P('U1', 50, 50, 1)] });
  report('a part is never called reachable when the calibration is in the old frame, even though the numbers would put it well inside', stateOf(h2, 'U1') === 'unknown' && !shortOf(h2, 'U1').includes('✓'));
  h.off(); h2.off();
}

// ============================== 6. nothing to judge: left out, bottom layer, no nozzle ==============================
{
  const h = await fresh();
  const comps = [P('A1', 50, 50, 1), P('A2', 50, 50, 1, { skip: true }), P('A3', 50, 50, 1, { side: 'bottom' }), P('A4', 50, 50, null), P('A5', 50, 50, 0), P('A6', 50, 50, '3'), P('A7', 50, 50, 1.5), P('A8', 50, 50, 'x'), P('A9', 5000, 5000, 1, { skip: true }), P('A10', 5000, 5000, 1, { side: 'bottom' }), P('A11', 5000, 5000, null)];
  setJob(h, { components: comps });
  const nas = {};
  for (const c of comps) nas[c.ref] = verdict(h, c.ref);
  report('a part that is taken off the list (skip), one on the bottom layer, and one with no usable nozzle (none, 0, 1.5, a word) is «na»: nothing is worked out for it, whatever its position, and it is not counted as out',
    nas.A1.state === 'ok' && ['A2', 'A3', 'A4', 'A5', 'A7', 'A8', 'A9', 'A10', 'A11'].every(r => nas[r].state === 'na') && nas.A2.code === 'skipped' && nas.A3.code === 'bottom' && nas.A4.code === 'no_nozzle' && nas.A9.code === 'skipped' && nas.A10.code === 'bottom' && nas.A11.code === 'no_nozzle'
    && h.page('reachBoardOutCount()') === 0, JSON.stringify(Object.entries(nas).map(([k, v]) => [k, v.state, v.code])));
  report('... a nozzle written as the string "3" is the nozzle 3 (the page keeps its select\'s value), and the row of each says what it is: «کنار گذاشته», «لایهٔ پایین», «بدون نازل» in the grey style, with the long reason in the title', nas.A6.state === 'ok'
    && shortOf(h, 'A2') === 'کنار گذاشته' && shortOf(h, 'A3') === 'لایهٔ پایین' && shortOf(h, 'A4') === 'بدون نازل' && reachCell(h, 'A4').includes('class="reach-na"') && stateOf(h, 'A3') === 'na'
    && titleOf(h, 'A3').includes('دستگاه فقط روی لایهٔ بالا می‌گذارد') && titleOf(h, 'A4').includes('نازلی داده نشده') && titleOf(h, 'A2').includes('از لیست نصب برداشته شده'));
  ['A2', 'A3', 'A4'].forEach(r => { note('na ' + r, shortOf(h, r)); note('na title ' + r, titleOf(h, r)); });
  // taking the part back onto the list makes it count again
  h.page("components.find(c => c.ref === 'A9').skip = false; components.find(c => c.ref === 'A9').nozzle = 1; renderPlacementTable();");
  report('putting a skipped part back on the list (and a nozzle on it) judges it: 5000 mm away is out, and the summary counts it', verdict(h, 'A9').state === 'no' && h.page('reachBoardOutCount()') === 1);
  report('the verdict function is total: nothing, a part with no fields, and a part with strange fields never throw (they are «na», or unknown)', (() => { try { return [h.page('reachPartVerdict(null).state'), h.page('reachPartVerdict(undefined).state'), h.page('reachPartVerdict({}).state'), h.page("reachPartVerdict({ nozzle: 1, x: null, y: null }).state"), h.page("reachPartVerdict({ nozzle: 1, x: 1, y: 2, side: 'top' }).state")].join(); } catch (e) { return String(e); } })() === 'na,na,na,unknown,ok');
  h.off();
}

// ============================== 7. the offset is labelled for what it is, and every text says «predicted» ==============================
{
  const h = await fresh();
  setJob(h, { components: [P('L1', 20, 20, 1), P('L2', 20, 20, 2), P('L3', 20, 20, 3), P('O1', -500, 20, 1), P('O2', -500, 20, 2), P('O3', -500, 20, 3)], origin: { x: 100, y: 100 } });
  const t = ref => titleOf(h, ref);
  report('the title of a verdict names the source of the nozzle\'s offset: nozzle 1 is the reference («نازل مرجع X/Y»), nozzle 2 is measured, nozzle 3 is the factory seed that nobody measured (and says so), for a part that reaches and for one that does not',
    ['L1', 'O1'].every(r => t(r).includes('نازل مرجع X/Y') && !t(r).includes('آفست کارخانه')) && ['L2', 'O2'].every(r => t(r).includes('آفست اندازه‌گیری‌شده') && !t(r).includes('نازل مرجع') && !t(r).includes('آفست کارخانه'))
    && ['L3', 'O3'].every(r => t(r).includes('آفست کارخانه، اندازه‌گیری نشده')), [t('L1'), t('L2'), t('L3')].map(s => s.slice(-200)).join(' // '));
  report('every title says the position of the nozzle and of the board is PREDICTED (از top_link و آفست … و از جای برد … نه اندازه‌گیری) and that it is not a permission to move (مجوز حرکت نیست: حرکت واقعی همهٔ بررسی‌های خودش را دارد)',
    ['L1', 'L2', 'L3', 'O1', 'O2', 'O3'].every(r => t(r).includes('نه اندازه‌گیری') && t(r).includes('مجوز حرکت نیست: حرکت واقعی همهٔ بررسی‌های خودش را دارد') && t(r).includes('پیش‌بینی')));
  report('and none of them says a position was taught, verified, measured or checked', ['L1', 'L2', 'L3', 'O1', 'O2', 'O3'].every(r => !/تأیید شد|تأیید شده|آموزش داده شد|اندازه‌گیری شد|بررسی شد|مجاز است|ایمن/.test(t(r))));
  report('a part that does not reach explains where the gantry would have to stand, which limit and by how much (O1: X must be -510? here G.x = 100 - 500 - 10 = -410, 430 mm short of 20)', t('O1').includes('گانتری باید روی X \u200E\u2212۴۱۰') && t('O1').includes('۴۳۰ میلی‌متر کم می‌آید') && t('O1').includes('حد پایین X برابر ۲۰'), t('O1').slice(0, 260));
  // the labels follow the calibration: once nozzle 3 is measured the title changes
  h.cal.nozzles['3'].calibrated = true;
  await h.page('reachEnsure(true)');
  report('when the calibration file says nozzle 3 was measured the next read changes the title (no longer «آفست کارخانه») and the table is redrawn by itself', t('L3').includes('آفست اندازه‌گیری‌شده') && !t('L3').includes('آفست کارخانه'));
  ['L1', 'L3', 'O1'].forEach(r => note('label ' + r, t(r)));
  h.off();
}

// ============================== 8. it only reads: nothing sent, nothing written ==============================
{
  const bad = [];
  let n = 0;
  for (const h of allPages) for (const r of h.requests) {
    n++;
    const okGet = r.method === 'GET' && (r.origin === 'localhost:8080' ? ['/api/status', '/api/run/status', '/api/calibration/get', '/api/cycle/data', '/api/jobs/list', '/api/job/load', '/api/frame/checks'].includes(r.path) : (r.origin === 'localhost:8082' || r.origin === 'localhost:8083'));
    const okPost = r.method === 'POST' && r.origin === 'localhost:8080' && r.path === '/api/production/stats';
    if (!okGet && !okPost) bad.push(r.method + ' ' + r.origin + r.path);
  }
  report(`in the ${allPages.length} pages and ${n} requests of this whole test nothing was sent but the page's own reads (status, the calibration file, the taught pockets, the job and the production counters): no write, no datagram, no motion, no feeder, no calibration or cycle file written`, allPages.length >= 15 && bad.length === 0, bad.slice(0, 5).join(', '));
  report('the page raised no uncaught error, never asked a question (no confirm) and never reloaded itself', allPages.every(h => h.errors.length === 0 && h.confirms.length === 0), allPages.map(h => h.errors.map(e => String(e && e.message)).join('|')).filter(Boolean).slice(0, 2).join(' | '));
  // drawing and judging write nothing into the job: every part, the origin, the panel and the marks are the same bytes after the marks were worked out for every part on every board
  {
    const h = allPages[allPages.length - 1];
    const snapOf = () => h.page('JSON.stringify([components, boardOrigin, panel, fiducials, fidResult])');
    setJob(h, { components: [P('Q1', 10, 10, 1), P('Q2', 400, 10, 8), P('Q3', 10, 10, null), P('Q4', 5, 5, 3, { skip: true }), P('Q5', null, 5, 2), P('Q6', 5, 5, 4, { side: 'bottom' })], origin: { x: 100, y: 100 }, panel: { cols: 2, rows: 2, pitch_x: 300, pitch_y: 200, skip: [] } });
    const before = snapOf();
    h.page('components.forEach(c => { reachPartVerdict(c); reachBoardBadge(c); reachPartVerdict(c, 0); reachBoardGeometry(c, 1); }); renderPlacementTable();');
    report('working the marks out for six parts (placed, out of reach, no nozzle, left out, a null coordinate, bottom layer) on a panel of four and drawing the table changes not one byte of the parts, the origin, the panel or the marks', snapOf() === before);
  }
  // every mark's own markup: a span, no handler
  const cells = [];
  for (const h of allPages) { const m = [...h.markup('pnpTableBody').matchAll(/<td style="white-space:nowrap;font-size:11\.5px">([\s\S]*?)<\/td>/g)].map(x => x[1]); cells.push(...m); }
  report(`the ${cells.length} marks the tables drew are each one span with a title, and have no button, no link, no onclick, no input`, cells.length >= 20 && cells.every(c => /^<span class="(reach-ok|tpv-bad|reach-unk|reach-na)" data-reach-board="(ok|no|unknown|na)" title="[^"]*">[^<]*<\/span>$/.test(c.trim())));
}

// ============================== 9. Persian ==============================
{
  const bad = shown.filter(([, t]) => BAD_WORDS.test(t) || !PERSIAN.test(t));
  report(`every sentence the mark showed in this test (${shown.length}: marks and their titles, in every state) is Persian and says nothing undefined, NaN, null or [object]`, shown.length > 60 && bad.length === 0, bad.slice(0, 3).map(([k, t]) => k + ': ' + t.slice(0, 60)).join(' | '));
  for (const h of allPages) h.off();
}
done();
