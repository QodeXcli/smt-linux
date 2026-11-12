// Offline test of the page's COV block and card (S3, 2026-11-11): the nozzle coverage table, "where would every nozzle's tip stand for every feeder and every
// part". The SERVER works every number out (cycle.ps1 Get-NozzleCoverage, GET and POST /api/nozzle/coverage, tested in scripts/test_nozzle_coverage.ps1); the
// page draws the answer, lets the owner click a cell for its numbers, and exports the same rows as CSV and JSON. The page's one inline script runs unchanged
// in a node vm against a stand-in DOM, a fake clock and a fake server that answers on localhost:8080 only. Nothing is contacted and nothing moves.
//
//   node scripts/test_nozzle_coverage_page.mjs [path/to/index.html]
//
// It is fed scripts/fixtures/nozzle_coverage_answer.json, the answer the PowerShell test proved the server makes for its base world (640 cells and a job of 8
// parts), so the page is held to the server's real answer and not to a shape the page's author imagined.
//
// What it proves:
//  - the card and the block are in the page once each: the card is a READ (no motion button, no data-motion), says «پیش‌بینی» for every tip position and
//    restates the residuals; the block names exactly one route (/api/nozzle/coverage, a GET and a POST, both through serverFetch), has no timer and no poll,
//    does no arithmetic of its own (none of the REACH block's functions, no subtraction of a calibration number), writes markup only through covPut, and
//    writes no storage;
//  - the matrix: 8 nozzles x 80 feeders = 640 cells, each one a button with a colour class AND a text mark (✓ n / ✗ n / ⛔ / —), the counts and the
//    per-nozzle summary agree with the server's, the provenance chips (reference / measured / factory, top_link's source, the old datum), the order block,
//    and a click on a cell shows its numbers (G, the margin and which limit, the provenance, the pocket, the datum, the declared pair);
//  - the job: the plan is built by buildRunPlan with its coverage option (the run check's format, nothing else is sent, no gantry position), the rows are
//    drawn and filtered, a changed job or fiducial read makes them stale and they are neither drawn nor exported;
//  - the exports: CSV and JSON carry the SAME rows (field for field, against the server's own answer), digits are ASCII with a point, a text a spreadsheet would
//    read as a formula gets an apostrophe in the CSV (and not in the JSON), fields are quoted, the CSV has a BOM and CRLF, a download is made only from what was
//    read, and an export sends nothing;
//  - failure: every coverage_* code and run_busy has Persian that says nothing moved; a lost, garbled, aborted or foreign answer keeps what was read and says
//    so; a second press while one is in flight is refused; a body that says it moved or wrote something is not taken for the table;
//  - the Persian tables hold an entry for every code the server's Get-CoverageCodes lists.
//
// WARNING Nothing here is a safety function. A green run says the page draws and exports what the server said, and that nothing in it sends or moves; it says
// nothing about where a tip really is. Every position on the card is a PREDICTION. The standing residuals are unchanged: a single-channel E-stop that needs a
// person, and it is the only stop known to reach all three controllers; no external device monitoring (EDM); no guard interlock; no controller- or
// drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing,
// so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser (the download itself, fonts, layout), and anything
// on the machine.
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
    posts: from => requests.slice(from || 0).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status'),
  };
  return h;
}

// ============================== the server's answer, and the fake server ==============================
const FIX = JSON.parse(readFileSync(join(here, 'fixtures', 'nozzle_coverage_answer.json'), 'utf8').replace(/^﻿/, ''));
const tableOf = () => { const t = clone(FIX); delete t.job; return t; };   // a GET's answer: the table, no job part
const serverText = readFileSync(join(here, '..', 'webui-server.ps1'), 'utf8').replace(/^﻿/, '');
const cycleText = readFileSync(join(here, '..', 'cycle.ps1'), 'utf8').replace(/^﻿/, '');
report('the golden answer is a whole one: kind nozzle_coverage, a prediction, 640 cells (75 ok, 69 out, 26 declared, 470 blank), 8 nozzles, 80 feeders, a job of 8 parts',
  FIX.kind === 'nozzle_coverage' && FIX.prediction === true && FIX.motion === false && FIX.written === false && FIX.cells.length === 640 && FIX.nozzles.length === 8 && FIX.feeders.length === 80
  && FIX.counts.ok === 75 && FIX.counts.out === 69 && FIX.counts.declared === 26 && FIX.counts.not_taught === 470 && FIX.job.parts === 8 && FIX.job.rows.length === 8);

process.setMaxListeners(100);
const pages = [];
// A page whose fake server answers GET with h.cov.get and POST with h.cov.post: a body, or a function returning the harness' own reply ({ body }, { throws },
// { garbage }, { hold, body }).
async function fresh(opts = {}) {
  const h = await bootPage();
  pages.push(h);
  h.cov = { get: opts.get === undefined ? tableOf() : opts.get, post: opts.post === undefined ? clone(FIX) : opts.post };
  const out = v => (typeof v === 'function' ? v() : { body: clone(v) });
  h.rules.push({ match: r => r.path === '/api/nozzle/coverage' && r.method === 'GET', reply: () => out(h.cov.get) });
  h.rules.push({ match: r => r.path === '/api/nozzle/coverage' && r.method === 'POST', reply: () => out(h.cov.post) });
  h.bootEnd = h.requests.length;
  return h;
}
const covReqs = (h, from = 0) => h.requests.slice(from).filter(r => r.path === '/api/nozzle/coverage');
const comp = (ref, pkg, x, y, rot, feeder, nozzle, over) => Object.assign({ ref, val: '', pkg, x, y, rot, side: 'top', skip: false, feeder, nozzle, verified: false }, over || {});
// The job the page holds: R1 (feeder 3, nozzle 1), R2 (feeder 3, nozzle 4), C1 (feeder 3, nozzle 8: an owner-declared pair), C2 (feeder 5, nozzle 2).
const JOB = [comp('R1', '0402', 10, 5, 0, 3, 1), comp('R2', '0402', 20, 5, 90, 3, 4), comp('C1', '0603', 10, 15, -90, 3, 8), comp('C2', '0402', 20, 15, 180, 5, 2)];
function setJob(h, list, origin) {
  h.page(`components = ${JSON.stringify(list)}; boardOrigin = ${JSON.stringify(origin === undefined ? { x: 100, y: 120 } : origin)};` +
    ` panel = { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] }; fidResult = null; fiducials = { mode: 'panel', tol_mm: 0.3, marks: [null, null] }; jobName = 'panel.csv';`);
  h.el('flipX').checked = false;
  h.el('flipY').checked = false;
}
// Every download the page makes is caught here instead of reaching the (absent) browser.
function captureDownloads(h) {
  h.page('globalThis.__dl = []; covDownload = (n, t, m) => { __dl.push({ n, t, m }); return true; };');
  return () => clone(h.page('__dl'));
}
// A CSV as a spreadsheet reads it (RFC 4180: CRLF between rows, quoted fields may hold a comma, a quote doubled, a line break).
function parseCsv(text) {
  const rows = [];
  let row = [], field = '', q = false, i = 0;
  if (text.charCodeAt(0) === 0xFEFF) i = 1;
  for (; i < text.length; i++) {
    const ch = text[i];
    if (q) { if (ch === '"') { if (text[i + 1] === '"') { field += '"'; i++; } else q = false; } else field += ch; }
    else if (ch === '"') q = true;
    else if (ch === ',') { row.push(field); field = ''; }
    else if (ch === '\r') { /* the \n that follows ends the row */ }
    else if (ch === '\n') { row.push(field); rows.push(row); row = []; field = ''; }
    else field += ch;
  }
  if (field !== '' || row.length) { row.push(field); rows.push(row); }
  return rows;
}
// What a CSV field must read back as for a JSON value: null is empty, a boolean is true/false, a number has a point and at most six decimals, and a TEXT that a
// spreadsheet would read as a formula starts with an apostrophe.
const wantCsv = v => {
  if (v === null || v === undefined) return '';
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  if (typeof v === 'number') return String(Number(v.toFixed(6)));
  const s = String(v);
  return /^[=+\-@\t\r]/.test(s) ? "'" + s : s;
};
const faDigits = s => String(s).replace(/\d/g, d => '۰۱۲۳۴۵۶۷۸۹'[d]);
// A margin to one decimal as the card writes it: the one-decimal rounding, except that a number which that rounding would turn into zero keeps its sign and
// shows three decimals (a point a micron outside a limit is «-۰٫۰۰۱», not the «۰» of a point exactly on it), and a hair under that is «≈۰» with its sign.
const faOne = v => {
  let s = String(Number(v.toFixed(1)));
  if (v !== 0 && Number(s) === 0) { const q = Number(v.toFixed(3)); s = q === 0 ? (v < 0 ? '-≈0' : '≈0') : String(q); }
  return faDigits(s.replace('.', '٫'));
};
// The rows of a job table (the job part's body, or its per-nozzle body) as text, one string per row.
const rowsOf = (h, id) => [...h.markup(id).matchAll(/<tr>([\s\S]*?)<\/tr>/g)].map(m => textOf(m[1].replace(/<\/td>/g, ' | ')));
const cellOf = (feeder, nozzle) => FIX.cells.find(c => c.feeder === feeder && c.nozzle === nozzle);
// The buttons of the matrix, as the page wrote them: { state, text, title, onclick, pressed }.
function buttonsOf(markup) {
  const out = [];
  for (const m of String(markup).matchAll(/<button type="button" class="cov-cell cov-(\w+)" onclick="covPick\((\d+),(\d+)\)" title="([^"]*)" aria-label="([^"]*)" aria-pressed="(true|false)">([^<]*)<\/button>/g)) {
    out.push({ state: m[1], feeder: +m[2], nozzle: +m[3], title: m[4], label: m[5], pressed: m[6] === 'true', text: m[7] });
  }
  return out;
}

// ============================== 0. the card and the block as built ==============================
const tabFeeders = html.indexOf('<div class="view-panel" id="tab-feeders">');
const cardAt = html.indexOf('<div class="card" id="covCard"');
const cardEnd = html.indexOf('<!-- ======================= FEEDERS AND HEIGHTS', cardAt);
const cardHtml = html.slice(cardAt, cardEnd);
report('the feeders tab has the card once, after the reach card and before the feeders-and-heights card',
  (html.match(/\sid="covCard"/g) || []).length === 1 && cardAt > html.indexOf('id="reachCard"') && cardAt > tabFeeders && cardEnd > cardAt && html.indexOf('id="fdhCard"') > cardAt);
report('... it is badged «فقط خواندن» and its title and its warning say «پیش‌بینی» (every tip position is a prediction), not a measurement',
  cardHtml.includes('فقط خواندن') && /<h2>[^<]*\(پیش‌بینی\)<\/h2>/.test(cardHtml) && /id="covWarn">[^<]*«پیش‌بینی»[^<]*نه اندازه‌گیری/.test(cardHtml));
report('... it has the five buttons (reload, the job, CSV of the cells, CSV of the parts, JSON) and no more, none a motion button (no data-motion), no script of its own',
  (cardHtml.match(/<button/g) || []).length === 5 && !/data-motion/.test(cardHtml) && !/<script/.test(cardHtml)
  && ['covReload()', "covExportCsv('cells')", "covExportCsv('job')", 'covExportJson()', 'covReadJob()'].every(o => cardHtml.includes(`onclick="${o}"`)));
report('... it says it is no safety function, that it moves nothing, sends nothing to a board and writes nothing to disk',
  cardHtml.includes('عملکرد ایمنی ندارد') && cardHtml.includes('چیزی را حرکت نمی‌دهد') && cardHtml.includes('چیزی را به بردها نمی‌فرستد') && cardHtml.includes('چیزی را روی دیسک نمی‌نویسد'));
report('... its standing warning (there from the first paint, before any read) restates every residual in Persian: the single-channel E-stop that needs a person, EDM, the guard interlock, no enforced travel limit, racking, the vendor boards, 106r',
  (() => { const at = cardHtml.indexOf('id="covWarn"'); const w = cardHtml.slice(at, cardHtml.indexOf('</div>', at)); return ['E-Stop', 'تک‌کاناله', 'EDM', 'قفل در محافظ', 'حد حرکت', 'Y1', 'Y2', 'تأیید نمی‌کنند', '106r'].every(x => w.includes(x)); })());
report('... the two tables scroll inside a box and keep their header row in view (a sticky thead in .cov-wrap), so a row far down the 80 is still read against its nozzle',
  (cardHtml.match(/class="tbl-host cov-wrap"/g) || []).length === 2 && /\.cov-wrap\s*\{[^}]*overflow-y:\s*auto/.test(html) && /\.cov-wrap thead th\s*\{[^}]*position:\s*sticky/.test(html));
report('... the matrix, the nozzle table, the chips, the provenance, the detail, the order block and the job tables have their hosts',
  ['covChips', 'covProv', 'covNozzleBody', 'covHead', 'covBody', 'covDetail', 'covOrder', 'covJobOut', 'covJobFilter', 'covJobNozzleBody', 'covJobBody', 'covOut', 'covAt'].every(i => cardHtml.includes(`id="${i}"`)));
report('... the legend gives the colour AND the text of each state (✓ ✗ ⛔ —), so the matrix does not rest on colour alone',
  (() => { const l = cardHtml.slice(cardHtml.indexOf('id="covLegend"'), cardHtml.indexOf('id="covLegend"') + 700); return ['✓', '✗', '⛔', '—'].every(m => l.includes(m)); })());
report('... the job filter offers all, problems, out, declared and blank',
  JSON.stringify([...cardHtml.slice(cardHtml.indexOf('id="covJobFilter"')).matchAll(/<option value="(\w+)"/g)].map(m => m[1]).slice(0, 5)) === JSON.stringify(['all', 'problems', 'out', 'declared', 'blank']));

const c0 = code.indexOf('// === COV BEGIN ===');
const c1 = code.indexOf('// === COV END ===');
const blk = code.slice(c0, c1);
const blkCode = blk.replace(/\/\/[^\n]*/g, '');
report('the block is found between its markers, after the RPL block and before the RUN block', c0 > code.indexOf('// === RPL END ===') && c1 > c0 && c1 < code.indexOf('// === RUN BEGIN ==='));
const routes = uniq([...blkCode.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block names exactly one route, /api/nozzle/coverage (found: ' + routes.join(', ') + '), reached by a GET and by a POST of JSON, both through serverFetch (so STOP aborts them)',
  JSON.stringify(routes) === JSON.stringify(['/api/nozzle/coverage']) && (blkCode.match(/serverFetch\(/g) || []).length === 2 && (blkCode.match(/method: 'GET'/g) || []).length === 1
  && /method: 'POST', headers: \{ 'Content-Type': 'application\/json' \}, body: JSON\.stringify\(plan\)/.test(blkCode));
report('... never a bare fetch, never api(); it moves nothing (no pageMotion, no jog, no moveto, no nozzle Z, no stop) and writes no storage',
  !/\bfetch\(/.test(blkCode.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(blkCode) && !/pageMotion|PAGE_MOTION|jogNozZ|moveCameraTo|\/api\/(jog|moveto|head|pump|run|feeder|stop|calibration|cycle)|localStorage|sessionStorage|indexedDB/.test(blkCode));
report('... no timer and no poll of its own, no eval, and markup is written in one place only, covPut (a cell, a chip, a table are escaped where they go in)',
  !/\bset(Interval|Timeout)\b|requestAnimationFrame|document\.write|\beval\(|new Function|insertAdjacentHTML|outerHTML/.test(blkCode)
  && [...blkCode.matchAll(/(\w+)\.innerHTML\s*=/g)].length === 1 && /function covPut\(id, html\) \{ const el = document\.getElementById\(id\); if \(el\) el\.innerHTML = html; \}/.test(blkCode));
report('... it does no gantry arithmetic of its own: none of the REACH block\'s functions, and no ASCII + - * / on a server number (G, margin, offset, tip, top_link)',
  !/\breach(Pair|Round3|Geometry|Matrix|Ensure|Shown|Read|Reload|Fa|Why)\w*\(/.test(blkCode) && !/\.(gx|gy|x_mm|y_mm|offset_x_mm|offset_y_mm|tip_dx_mm|tip_dy_mm|margin_mm|pick_gx|pick_gy|place_gx|place_gy|place_x|place_y)\s*[-+*\/]/.test(blkCode)
  && !/[-+*\/]\s*\w+\.(gx|gy|x_mm|y_mm|offset_x_mm|offset_y_mm|tip_dx_mm|tip_dy_mm|margin_mm)\b/.test(blkCode.replace(/\w+\.(gx|gy)\s*,/g, '')));
report('... and the one thing it takes from the REACH side is nothing: its names are cov/COV, and buildRunPlan, rplJobText, serverFetch, jsonOr, translateRefusal, faNum, tpvFa, tpvSay, esc, NOZ_REFERENCE_FA, fidResult, components',
  (() => {
    const own = new Set([...blkCode.matchAll(/(?:function|const|let)\s+(cov[A-Za-z0-9_]*|COV[A-Za-z0-9_]*)/g)].map(m => m[1]));
    const used = uniq([...blkCode.matchAll(/\b(reach[A-Za-z0-9_]*|REACH[A-Za-z0-9_]*|tpvAscii|tipgo[A-Za-z0-9_]*|fdh[A-Za-z0-9_]*|FDH[A-Za-z0-9_]*)\b/g)].map(m => m[1]));
    return own.size > 25 && used.length === 0;
  })());
report('the block restates the residuals (single-channel E-stop and the only stop to reach all three controllers, EDM, 106r, racking, vendor boards) and says it is not a safety function',
  /single-channel/.test(blk) && /only stop\s*(\/\/\s*)?known to reach all three controllers/.test(blk) && /EDM/.test(blk) && /106r/.test(blk) && /racking/.test(blk) && /acknowledge nothing/.test(blk) && /not a safety function/.test(blk));
report('the tab hook: opening the feeders tab calls covShown (setTab)', /if \(name === 'feeders'\) covShown\(\);/.test(code));
report('the stand-ins for the card\'s buttons exist as functions: covReload, covReadJob, covExportCsv, covExportJson, covPick, covSetFilter, covShown',
  ['covReload', 'covReadJob', 'covExportCsv', 'covExportJson', 'covPick', 'covSetFilter', 'covShown'].every(n => new RegExp(`function ${n}\\(`).test(blkCode)));

// The refusal codes: the server's route, the page's table.
const routeAt = serverText.indexOf('if ($urlPath -eq "/api/nozzle/coverage"');
const routeRest = serverText.slice(routeAt + 30);
const routeText = serverText.slice(routeAt, routeAt + 30 + Math.max(0, routeRest.search(/\n {12}if \(\$urlPath -eq "/)));
report('the route of the server is found in webui-server.ps1 (one, GET and POST) and is short of the next route', routeAt > 0 && routeText.length > 1000 && routeText.length < 12000 && serverText.indexOf('if ($urlPath -eq "/api/nozzle/coverage"', routeAt + 10) < 0, String(routeText.length));
const routeCodes = uniq([...routeText.matchAll(/code = "(coverage_[a-z_]+)"/g)].map(m => m[1]));
report('the server\'s route refuses with exactly coverage_body, coverage_failed, coverage_plan_invalid, coverage_stopped and coverage_unavailable',
  JSON.stringify(routeCodes) === JSON.stringify(['coverage_body', 'coverage_failed', 'coverage_plan_invalid', 'coverage_stopped', 'coverage_unavailable']), routeCodes.join(', '));
// The codes of Get-CoverageCodes, read out of cycle.ps1.
const codesAt = cycleText.indexOf('function Get-CoverageCodes');
const codesText = cycleText.slice(codesAt, cycleText.indexOf('\n}', codesAt));
const codesOf = key => [...(codesText.match(new RegExp(`${key} = @\\(([^)]*)\\)`)) || ['', ''])[1].matchAll(/'([a-z_]+)'/g)].map(m => m[1]);
const CODES = { blank: codesOf('blank'), job_blank: codesOf('job_blank'), states: codesOf('states'), offset_states: codesOf('offset_states'), datum_states: codesOf('datum_states'),
  top_link_sources: codesOf('top_link_sources'), agreements: codesOf('agreements'), directions: codesOf('directions') };
report('Get-CoverageCodes was read out of cycle.ps1: 7 blank reasons, 2 job-only, 4 states, 5 offset states, 3 datum states, 3 top_link sources, 4 agreements, 5 directions',
  CODES.blank.length === 7 && CODES.job_blank.length === 2 && CODES.states.length === 4 && CODES.offset_states.length === 5 && CODES.datum_states.length === 3 && CODES.top_link_sources.length === 3
  && CODES.agreements.length === 4 && CODES.directions.length === 5, JSON.stringify(CODES));

// ============================== 1. the Persian tables ==============================
{
  const h = await fresh();
  const keys = name => h.page(`Object.keys(${name})`);
  const miss = (name, list) => list.filter(c => !keys(name).includes(c));
  report('COV_BLANK_FA has an entry for every blank reason and every job-only blank reason of the server, and keeps none for a code the server does not have',
    miss('COV_BLANK_FA', [...CODES.blank, ...CODES.job_blank]).length === 0 && keys('COV_BLANK_FA').every(c => [...CODES.blank, ...CODES.job_blank].includes(c)), miss('COV_BLANK_FA', [...CODES.blank, ...CODES.job_blank]).join(','));
  report('COV_STATE_FA, COV_OFFSET_FA, COV_DATUM_FA, COV_TOPLINK_FA, COV_AGREE_FA and COV_DIR_FA each have an entry for every code of their kind',
    miss('COV_STATE_FA', CODES.states).length === 0 && miss('COV_OFFSET_FA', CODES.offset_states).length === 0 && miss('COV_DATUM_FA', CODES.datum_states).length === 0
    && miss('COV_TOPLINK_FA', CODES.top_link_sources).length === 0 && miss('COV_AGREE_FA', CODES.agreements).length === 0 && miss('COV_DIR_FA', CODES.directions).length === 0,
    [miss('COV_STATE_FA', CODES.states), miss('COV_OFFSET_FA', CODES.offset_states), miss('COV_DATUM_FA', CODES.datum_states), miss('COV_TOPLINK_FA', CODES.top_link_sources), miss('COV_AGREE_FA', CODES.agreements), miss('COV_DIR_FA', CODES.directions)].join('|'));
  const all = [];
  for (const t of ['COV_BLANK_FA', 'COV_STATE_FA', 'COV_OFFSET_FA', 'COV_DATUM_FA', 'COV_TOPLINK_FA', 'COV_AGREE_FA', 'COV_DIR_FA', 'COV_EDGE_FA']) for (const k of keys(t)) all.push([t + '.' + k, h.page(`${t}[${JSON.stringify(k)}]`)]);
  report('every one of those entries is Persian text (' + all.length + ' entries)', all.every(([, v]) => typeof v === 'string' && PERSIAN.test(v) && v.length > 3), all.filter(([, v]) => !(typeof v === 'string' && PERSIAN.test(v))).map(a => a[0]).join(', '));
  report('the four states are told by a mark as well as by a colour: COV_MARK is ✓ ✗ ⛔ — and the class of a cell is cov-ok, cov-out, cov-declared or cov-blank',
    JSON.stringify(h.page('COV_MARK')) === JSON.stringify({ ok: '✓', out: '✗', declared: '⛔', blank: '—' }) && ['cov-ok', 'cov-out', 'cov-declared', 'cov-blank'].every(c => html.includes('.' + c + ' {')));
  const fa = routeCodes.map(c => [c, h.page(`REFUSAL_CODE_FA.${c}`)]);
  report('each coverage_* code of the route is in REFUSAL_CODE_FA, in Persian, and says that nothing moved', fa.every(([, t]) => typeof t === 'string' && PERSIAN.test(t) && /حرکت/.test(t)), fa.filter(([, t]) => !(typeof t === 'string' && /حرکت/.test(t))).map(a => a[0]).join(', '));
  report('... and run_busy (the route is not on the busy allowlist) is there too, in Persian', typeof h.page('REFUSAL_CODE_FA.run_busy') === 'string' && PERSIAN.test(h.page('REFUSAL_CODE_FA.run_busy')));
  const resid = h.page('COV_RESIDUALS_FA');
  report('COV_RESIDUALS_FA restates every standing residual in Persian: the single-channel E-stop that needs a person, EDM, the guard interlock, no enforced travel limit, racking, the vendor boards, 106r',
    ['E-Stop', 'تک‌کاناله', 'EDM', 'قفل در محافظ', 'حد حرکت', 'Y1', 'Y2', 'تأیید نمی‌کنند', '106r'].every(w => resid.includes(w)) && resid.includes('عملکرد ایمنی ندارد'));
  report('COV_NO_MOTION_FA says nothing moved, nothing was sent to a board and nothing was written', h.page('COV_NO_MOTION_FA') === 'هیچ حرکتی انجام نشد، چیزی به بردها فرستاده نشد و چیزی نوشته نشد.');
  const sr = ['COV_SRC_FA', 'COV_DSRC_FA'].flatMap(tn => keys(tn).map(k => [tn + '.' + k, h.page(`${tn}[${JSON.stringify(k)}]`)]));
  report('COV_DSRC_FA has the three datum sources the server writes (switch_home, mark, corner_manual) and COV_SRC_FA the record sources, every entry Persian; a source the page has no Persian for is shown as it is (a datum source) or as «ناشناخته (code)» (a record source), and an empty one as «نامعلوم»',
    JSON.stringify(keys('COV_DSRC_FA').sort()) === JSON.stringify(['corner_manual', 'mark', 'switch_home']) && sr.length >= 12 && sr.every(([, v]) => typeof v === 'string' && PERSIAN.test(v))
    && h.page("covDatumSrcText('switch_home')") === 'Home روی سنسورها' && h.page("covDatumSrcText('brand_new')") === 'brand_new' && h.page("covDatumSrcText('')") === 'نامعلوم' && h.page('covDatumSrcText(null)') === 'نامعلوم'
    && h.page("covSrcText('legacy')") === 'از نرم‌افزار قدیمی' && h.page("covSrcText('zz_new')") === 'ناشناخته (zz_new)' && h.page('covSrcText(undefined)') === 'نامعلوم' && h.page("covSrcText('')") === 'نامعلوم', sr.filter(([, v]) => !PERSIAN.test(v)).map(a => a[0]).join(','));
  const n1 = v => h.page(`covNum1(${v})`);
  report('covNum1 (a margin to one decimal): 23.25 is «۲۳٫۳», exactly 0 and -0 are «۰», a number the rounding would zero keeps its sign and three decimals (0.04 «۰٫۰۴», -0.001 «-۰٫۰۰۱», 0.001 «۰٫۰۰۱»), a hair under that is «≈۰» or «-≈۰», and a non-number is «نامعلوم»',
    n1('23.25') === '۲۳٫۳' && n1('0') === '۰' && n1('-0') === '۰' && n1('0.04') === '۰٫۰۴' && n1('-0.001') === '-۰٫۰۰۱' && n1('0.001') === '۰٫۰۰۱' && n1('0.0004') === '≈۰' && n1('-0.0004') === '-≈۰'
    && n1('-88') === '-۸۸' && n1('-0.7') === '-۰٫۷' && n1('NaN') === 'نامعلوم' && n1('Infinity') === 'نامعلوم' && n1('null') === 'نامعلوم' && n1("'5'") === 'نامعلوم', [n1('0.04'), n1('-0.001'), n1('0.0004')].join(' '));
  const bz = h.page('COV_BUSY_FA');
  report('COV_BUSY_FA (the card\'s own run_busy text) says the table is not read while a run is running or pausing, that the run goes on, that nothing needs pressing, and that nothing moved or was written; it does not tell the person to pause or press STOP',
    PERSIAN.test(bz) && bz.includes('در حال اجرا') && bz.includes('اجرا ادامه دارد') && bz.includes('چیزی لازم نیست بزنید') && bz.includes('هیچ حرکتی انجام نشد') && !/STOP بزنید|«مکث» را بزنید/.test(bz));
  report('the two stale texts differ: one says the JOB (or the fiducial read) changed, the other that a later read of the TABLE found another calibration, pocket, datum or limit; both say the part is not shown or exported',
    h.page('COV_STALE_JOB_FA') !== h.page('COV_STALE_TABLE_FA') && h.page('COV_STALE_JOB_FA').includes('کار') && h.page('COV_STALE_TABLE_FA').includes('جدول فیدرها') && ['COV_STALE_JOB_FA', 'COV_STALE_TABLE_FA'].every(n => /نشان داده یا صادر نمی‌شو(د|ند)/.test(h.page(n))));
  h.off();
}

// ============================== 2. boot: nothing is read until the owner asks ==============================
{
  const h = await fresh();
  report('the page runs its inline script in the vm with no uncaught error, and the card has read nothing at boot (no coverage request, no answer held, nothing in flight)',
    h.errors.length === 0 && covReqs(h).length === 0 && h.page('COV.answer') === null && h.page('COV.loading') === null && h.page('COV.job') === null);
  await h.advance(120000);
  report('... and nothing is polled: two minutes of clock later there is still no coverage request', covReqs(h).length === 0);
  report('before a read the card says so, and an export has nothing to give (it answers false, makes no download, and says why)',
    (() => { const dl = captureDownloads(h); const a = h.page("covExportCsv('cells')"), b = h.page('covExportJson()'), c = h.page("covExportCsv('job')"); return a === false && b === false && c === false && dl().length === 0 && /صادر کردن نیست/.test(h.text('covOut')); })());
  h.off();
}

// ============================== 3. the table: a GET, the matrix, the counts, the chips ==============================
{
  const h = await fresh();
  const from = h.requests.length;
  const ok = await h.page('covReload()');
  const rq = covReqs(h, from);
  report('«خواندن جدول فیدرها از سرور» sends one GET of /api/nozzle/coverage with no body and no other request that is not a read (no POST of any kind)',
    ok === true && rq.length === 1 && rq[0].method === 'GET' && rq[0].body === null && h.requests.slice(from).filter(r => r.method === 'POST' && r.path !== '/api/status').length === 0, JSON.stringify(rq));
  const btns = buttonsOf(h.markup('covBody'));
  report('the matrix has 640 cells: a button for every feeder x nozzle, in the server\'s order, each with an aria-label that equals its title',
    btns.length === 640 && btns.every((b, i) => b.feeder === Math.floor(i / 8) + 1 && b.nozzle === (i % 8) + 1 && b.title === b.label), String(btns.length));
  const by = s => btns.filter(b => b.state === s);
  report('... 75 are cov-ok, 69 cov-out, 26 cov-declared, 470 cov-blank: the server\'s counts, as classes',
    by('ok').length === 75 && by('out').length === 69 && by('declared').length === 26 && by('blank').length === 470, ['ok', 'out', 'declared', 'blank'].map(s => by(s).length).join('/'));
  const mark = { ok: '✓', out: '✗', declared: '⛔', blank: '—' };
  const badText = btns.filter(b => {
    const c = cellOf(b.feeder, b.nozzle);
    if (b.state !== c.state) return true;
    if (c.state === 'ok' || c.state === 'out') return b.text !== `${mark[c.state]} ${faOne(c.margin_mm)}`;
    return b.text !== mark[c.state];
  });
  report('... and each one is colour AND text: ✓ and the margin for a cell inside the limits, ✗ and the (negative) margin outside, ⛔ for a declared pair, — for a pocket not taught; every state and every margin is the server\'s, for all 640',
    badText.length === 0, badText.slice(0, 3).map(b => `${b.feeder}/${b.nozzle}: ${b.state} "${b.text}"`).join(' | '));
  const get = (f, n) => btns.find(b => b.feeder === f && b.nozzle === n);
  report('hand-checked cells: feeder 3 nozzle 1 «✓ ۲۳٫۳» (G Y 43.25 is 23.25 from the low Y limit), feeder 10 nozzle 5 «✗ -۸۸», feeder 1 nozzle 8 «⛔», feeder 5 nozzle 1 «—»',
    get(3, 1).text === '✓ ۲۳٫۳' && get(10, 5).text === '✗ -۸۸' && get(1, 8).text === '⛔' && get(5, 1).text === '—', [get(3, 1).text, get(10, 5).text, get(1, 8).text, get(5, 1).text].join(' | '));
  report('a cell a micron outside a limit shows its sign and three decimals, never the «۰» of a cell exactly on the limit: feeder 11 nozzle 1 «✗ -۰٫۰۰۱», feeder 14 nozzle 1 «✓ ۰»',
    cellOf(11, 1).state === 'out' && cellOf(11, 1).margin_mm === -0.001 && get(11, 1).text === '✗ -۰٫۰۰۱' && cellOf(14, 1).state === 'ok' && cellOf(14, 1).margin_mm === 0 && get(14, 1).text === '✓ ۰', [get(11, 1).text, get(14, 1).text].join(' | '));
  report('... the title of a cell is a Persian sentence with the pair, the state, the predicted gantry point and the margin with the limit it is measured to',
    get(3, 1).title.includes('فیدر ۳، نازل ۱') && get(3, 1).title.includes('می‌رسد') && get(3, 1).title.includes('جای گانتری (پیش‌بینی) X ۱۸۷٫۵، Y ۴۳٫۲۵') && get(3, 1).title.includes('فاصله تا حد پایین Y: ۲۳٫۲۵ mm')
    && get(5, 1).title.includes('جای جیب این فیدر آموزش داده نشده'), get(3, 1).title);
  const head = h.markup('covHead');
  report('the matrix\'s head has the 8 nozzles with their letters, and every row has the feeder\'s number (80 rows)',
    (head.match(/<th>N[۰-۹]+<br>/g) || []).length === 8 && head.includes('<th>N۱<br><span class="note">A</span></th>') && head.includes('<th>N۸<br><span class="note">H</span></th>') && (h.markup('covBody').match(/<th scope="row">F[۰-۹]+/g) || []).length === 80);
  report('a feeder not taught is badged «آموزش‌نداده» (61 of them), one taught under the old datum is badged «⚠ دیتوم قدیمی» (1: feeder 20)',
    (h.markup('covBody').match(/آموزش‌نداده/g) || []).length === 61 && (h.markup('covBody').match(/⚠ دیتوم قدیمی/g) || []).length === 1 && /<th scope="row">F۲۰ <span class="cov-chip cov-chip-warn"[^>]*>⚠ دیتوم قدیمی/.test(h.markup('covBody')));
  const nb = h.markup('covNozzleBody');
  const rows = [...nb.matchAll(/<tr>([\s\S]*?)<\/tr>/g)].map(m => textOf(m[1].replace(/<\/td>/g, ' | ')));
  report('the per-nozzle summary has 8 rows, each with the nozzle, its offset, where the offset comes from, the PREDICTED tip, and the counts reachable / out / declared / not taught / no data',
    rows.length === 8 && rows[0].startsWith('N۱ (A) | ۰ ، ۰ | نازل مرجع X/Y | ۱۲٫۵ ، -۳٫۲۵ (پیش‌بینی) | ۱۰ | ۵ | ۱۴ | ۵۱ | ۰ |') && rows[1].includes('اندازه‌گیری‌شده') && rows[2].includes('کارخانه (اندازه‌گیری نشده)'), rows[0]);
  const pnBad = FIX.per_nozzle.filter((p, i) => !rows[i].includes(`| ${faDigits(p.ok)} | ${faDigits(p.out)} | ${faDigits(p.declared)} | ${faDigits(p.not_taught)} | ${faDigits(p.no_data)} |`));
  report('... every nozzle\'s five counts are the server\'s per-nozzle summary, and the smallest margin is named with its feeder and its limit (nozzle 1: -33.25, feeder 2, high Y)',
    pnBad.length === 0 && rows[0].includes('-۳۳٫۲۵ (فیدر ۲، حد بالای Y)'), pnBad.map(p => p.nozzle).join(','));
  const chips = h.markup('covChips');
  report('the provenance chips: nozzle 1 is the reference («نازل مرجع X/Y»), 2 and 4 to 8 are measured, 3 is factory (a different colour class each), and the chips for top_link and the old datum follow',
    chips.includes('<span class="cov-chip cov-chip-ref">N۱: نازل مرجع X/Y</span>') && chips.includes('<span class="cov-chip cov-chip-ok">N۲: اندازه‌گیری‌شده</span>') && chips.includes('<span class="cov-chip cov-chip-warn">N۳: کارخانه (اندازه‌گیری نشده)</span>')
    && (chips.match(/cov-chip-ok">N[۰-۹]: اندازه‌گیری‌شده/g) || []).length === 6 && chips.includes('top_link: اثر نازل ۱ روی دوربین بالا (imprint)') && chips.includes('⚠ ۱ فیدر با دیتوم قدیمی'), chips);
  const prov = h.text('covProv');
  report('the provenance text names top_link\'s own source text and says it has NO measured flag, names the datum in force, and explains reference / measured / factory',
    prov.includes('top_link: X ۱۲٫۵، Y -۳٫۲۵ میلی‌متر') && prov.includes('imprint, top camera 2026-11-10 09:00') && prov.includes('پرچم «اندازه‌گیری‌شده» ندارد') && prov.includes('دیتوم فعلی گانتری: «D1» (Home روی سنسورها)') && !prov.includes('switch_home')
    && prov.includes('پرچم calibrated') && prov.includes('کارخانه'), prov);
  const out = h.text('covOut');
  report('the status line gives the size and the counts, says nothing moved and was sent and written, and restates the residuals; it is a warning (cells are out of limits)',
    out.includes('۸ نازل × ۸۰ فیدر = ۶۴۰ خانه') && out.includes('می‌رسد ۷۵') && out.includes('بیرون از حد ۶۹') && out.includes('۱۹ فیدر آموزش داده شده است و ۶۱ نه') && out.includes('هیچ حرکتی انجام نشد')
    && out.includes('E-Stop') && out.includes('EDM') && out.includes('106r') && /tpv-warn/.test(h.cls('covOut')), out);
  const ord = h.text('covOrder');
  report('the order block: the direction in Persian, the tips from low X to high X with their numbers, the gaps, the agreement with the owner\'s declared reach, and «display only: nothing is refused or locked»',
    ord.includes(h.page('COV_DIR_FA.ascending')) && ord.includes('ترتیب از X کم به زیاد: N۱ (۱۲٫۵) ← N۲ (۳۴٫۷۵) ← N۳ (۵۶٫۷)') && ord.includes('N۸ (۱۶۶٫۵)') && ord.includes('کمترین ۲۱٫۹، بیشترین ۲۲٫۲۵، میانه ۲۱٫۹۵')
    && ord.includes('با اعلام صاحب دستگاه هم‌سو است') && ord.includes('فقط نمایش است: هیچ چیز با این بلوک رد یا قفل نمی‌شود') && !/tpv-warn/.test(h.cls('covOrder')), ord);
  report('... and while one nozzle\'s offset is a factory seed (nozzle 3) the block earns no ✓: its direction and agreement lines carry a bullet, and a ⚠ line names the unmeasured nozzle and says the order proves nothing',
    !ord.includes('✓') && ord.includes('• ' + h.page('COV_DIR_FA.ascending') + '.') && ord.includes('• با اعلام صاحب دستگاه هم‌سو است') && ord.includes('⚠ آفست این نازل‌ها اندازه‌گیری نشده است (N۳: کارخانه (اندازه‌گیری نشده))') && ord.includes('چیزی را ثابت نمی‌کند'), ord);
  report('... and the word «پیش‌بینی» is on the nozzle table\'s tips, the tip column\'s head and the order block\'s own text',
    rows.every(r => r.includes('(پیش‌بینی)')) && html.slice(cardAt, cardEnd).includes('جای نوک نسبت به شمارندهٔ گانتری (پیش‌بینی)') && ord.includes('(پیش‌بینی)'));
  report('the read time is shown', /^آخرین خواندن از سرور: .+/.test(h.text('covAt')));
  report('with no job read the job part says so and draws nothing: no row, no per-nozzle line',
    h.markup('covJobBody') === '' && h.markup('covJobNozzleBody') === '' && /کاری بارگذاری نشده است|هنوز خواسته نشده/.test(h.text('covJobOut')));

  // ---- click a cell ----
  h.page('covPick(3, 1)');
  const d1 = h.text('covDetail');
  report('a click on feeder 3 nozzle 1 shows its numbers: the pocket and how it was taught, top_link and its source, the offset and its provenance, G (prediction), the tip, the margin and its limit',
    d1.includes('فیدر ۳، نازل ۱ (A): می‌رسد') && d1.includes('جیب آموزش‌دیده با دوربین بالا: X ۲۰۰، Y ۴۰ (دیتوم جیب: D1 / Home روی سنسورها — دیتوم فعلی)') && !d1.includes('switch_home') && !d1.includes('taught_topcam') && d1.includes('top_link: X ۱۲٫۵، Y -۳٫۲۵ (منبع: «imprint, top camera 2026-11-10 09:00»؛ اثر نازل ۱ روی دوربین بالا (imprint)؛ پرچم اندازه‌گیری ندارد)')
    && d1.includes('آفست نازل ۱: X ۰، Y ۰ — نازل مرجع X/Y (منبع: «factory seed»)') && d1.includes('جای گانتری G = جای جیب − top_link − آفست = X ۱۸۷٫۵، Y ۴۳٫۲۵ میلی‌متر (پیش‌بینی).')
    && d1.includes('جای نوک (پیش‌بینی) = G + top_link + آفست: روی جیب، X ۲۰۰، Y ۴۰؛ این جای نوک اندازه‌گیری نشده است.') && d1.includes('فاصله تا نزدیک‌ترین حد نرم: ۲۳٫۲۵ میلی‌متر، حد پایین Y؛ داخل حدهای نرم'), d1);
  const pressed = buttonsOf(h.markup('covBody')).filter(b => b.pressed);
  report('... and exactly that cell is marked pressed (aria-pressed), so the choice is told to a screen reader too', pressed.length === 1 && pressed[0].feeder === 3 && pressed[0].nozzle === 1);
  h.page('covPick(3, 3)');
  const d3 = h.text('covDetail');
  report('a factory nozzle (3) says «کارخانه (اندازه‌گیری نشده)» beside its offset and its source «factory seed»', d3.includes('آفست نازل ۳: X ۴۴٫۲، Y ۰٫۲ — کارخانه (اندازه‌گیری نشده) (منبع: «factory seed»)'), d3);
  h.page('covPick(1, 8)');
  const d8 = h.text('covDetail');
  report('a declared pair (feeder 1, nozzle 8) says the owner declared it unreachable and that this always refuses, with its numbers (the arithmetic agrees: it falls off the low-X end)',
    d8.includes('فیدر ۱، نازل ۸ (H): اعلام: نمی‌رسد') && d8.includes('صاحب دستگاه اعلام کرده که نازل ۸ به فیدر ۱ نمی‌رسد، و همین همیشه رد می‌شود.') && d8.includes(h.page('COV_AGREE_FA.agrees')) && d8.includes('X -۶۶٫۵، Y ۲۰۳٫۳ میلی‌متر (پیش‌بینی)') && d8.includes('حد پایین X'), d8);
  h.page('covPick(5, 1)');
  const d5 = h.text('covDetail');
  report('a pocket not taught (feeder 5): says so, has no number, and gives the reason in Persian',
    d5.includes('جای جیب این فیدر آموزش داده نشده است.') && d5.includes('جای گانتری حساب نشد: جای جیب این فیدر آموزش داده نشده.') && !d5.includes('G ='), d5);
  h.page('covPick(20, 1)');
  const d20 = h.text('covDetail');
  report('a pocket taught under another datum (feeder 20) carries the warning that the cell may be wrong, and the datum state «دیتوم قدیمی»',
    d20.includes('⚠ این جیب با دیتوم دیگری آموزش داده شده') && d20.includes('دیتوم جیب: D0 / گوشهٔ دستی — دیتوم قدیمی') && !d20.includes('corner_manual'), d20);
  h.page('covPick(999, 1)');
  report('a cell that is not in the answer says so and breaks nothing', h.text('covDetail').includes('این خانه در جواب سرور نیست.') && h.errors.length === 0);
  h.page('covPick("a", null)');
  report('... and a click with a value that is not a number is ignored', h.errors.length === 0);
  report('the click reads nothing and sends nothing: still one coverage request', covReqs(h, from).length === 1);
  h.off();
}

// ============================== 4. hostile text from a file is never markup ==============================
{
  const t = tableOf();
  t.nozzles[0].letter = '<i>A</i>';
  t.nozzles[0].offset_source = '<img src=x onerror=alert(1)>';
  t.calibration.top_link.source = '<script>alert(2)</script>';
  t.calibration.top_link.source_kind = 'imprint';
  t.feeders[2].xy_source = '"><b>x</b>';
  const h = await fresh({ get: t });
  await h.page('covReload()');
  const all = ['covHead', 'covBody', 'covNozzleBody', 'covChips'].map(i => h.markup(i)).join('');
  report('a nozzle letter or a source text with markup in it is escaped wherever it goes into HTML (the head, the nozzle table), and the rest is written as text',
    !/<i>A<\/i>|<img |<script>|<b>x<\/b>/.test(all) && h.markup('covHead').includes('&lt;i&gt;A&lt;/i&gt;') && h.markup('covNozzleBody').includes('&lt;i&gt;A&lt;/i&gt;') && h.errors.length === 0);
  h.page('covPick(3, 1)');
  report('... in the detail and the provenance it is text (textContent), shown as written', h.text('covProv').includes('<script>alert(2)</script>') && h.text('covDetail').includes('"><b>x</b>'));
  h.off();
}

// ============================== 4b. the feeder switch, the sources, the datum chip, the order's tick: an answer that differs from the golden one ==============================
{
  const t = tableOf();
  t.feeders[2].enabled = false;    // feeder 3: switched off in feeders.json
  t.feeders[4].enabled = null;     // feeder 5: the file could not say
  const h = await fresh({ get: t });
  await h.page('covReload()');
  const body = h.markup('covBody');
  const rowHead = f => (body.match(new RegExp(`<th scope="row">F${faDigits(f)}[\\s\\S]*?</th>`)) || [''])[0];
  report('a feeder switched off in feeders.json is badged «غیرفعال» on its row, once and only there (feeder 4, which is on, and feeder 5, whose flag is unknown, carry none), and the badge says the run check refuses a part from it and that the row\'s cells are not changed by it',
    (body.match(/>غیرفعال<\/span>/g) || []).length === 1 && rowHead(3).includes('>غیرفعال</span>') && rowHead(3).includes('feeder_disabled') && rowHead(3).includes('عوض نشده‌اند') && !rowHead(4).includes('غیرفعال') && !rowHead(5).includes('غیرفعال'), rowHead(3));
  const row3 = buttonsOf(body).filter(b => b.feeder === 3);
  report('... the 8 cells of that row are the server\'s cells as they were (the table shows the switch, the run check applies it): same states and the same text as the golden answer',
    row3.length === 8 && row3.every(b => b.state === cellOf(3, b.nozzle).state && b.text === (cellOf(3, b.nozzle).state === 'ok' || cellOf(3, b.nozzle).state === 'out' ? `${({ ok: '✓', out: '✗' })[cellOf(3, b.nozzle).state]} ${faOne(cellOf(3, b.nozzle).margin_mm)}` : b.text)));
  h.page('covPick(3, 1)');
  const dOff = h.text('covDetail');
  h.page('covPick(4, 1)');
  const dOn = h.text('covDetail');
  report('a click on a cell of that feeder says it is switched off, that the run check would refuse a part from it (feeder_disabled), and that this cell is as if it were on; a cell of a feeder that is on says none of it',
    dOff.includes('⚠ این فیدر در فایل فیدرها غیرفعال است') && dOff.includes('feeder_disabled') && dOff.includes('این خانه از این بابت عوض نشده است') && !dOn.includes('غیرفعال'), dOff);
  const dl = captureDownloads(h);
  h.page("covExportCsv('cells')");
  const csv = parseCsv(dl()[0].t);
  const fe = csv[0].indexOf('feeder_enabled');
  const col = f => uniq(csv.slice(1).filter(r => r[csv[0].indexOf('feeder')] === String(f)).map(r => r[fe])).join('|');
  report('the cells CSV has the feeder\'s switch in feeder_enabled: false for feeder 3, true for feeder 4, empty (unknown) for feeder 5', fe > 0 && col(3) === 'false' && col(4) === 'true' && col(5) === '');
  h.off();
}
{
  // how a pocket was recorded: the record source in Persian, an unknown one shown as unknown, and only taught_topcam is called taught with the top camera
  const t = tableOf();
  t.feeders.find(f => f.feeder === 3).xy_source = 'legacy';
  t.feeders.find(f => f.feeder === 10).xy_source = 'brand_new_source';
  t.feeders.find(f => f.feeder === 11).xy_source = null;
  const h = await fresh({ get: t });
  await h.page('covReload()');
  h.page('covPick(3, 1)'); const d3 = h.text('covDetail');
  h.page('covPick(10, 1)'); const d10 = h.text('covDetail');
  h.page('covPick(11, 1)'); const d11 = h.text('covDetail');
  h.page('covPick(14, 1)'); const d14 = h.text('covDetail');
  report('a pocket whose record is not taught_topcam is shown as a record with its source in Persian and is NOT called taught with the top camera (feeder 3, legacy), an unknown source is «ناشناخته (code)» (feeder 10), a missing one «نامعلوم» (feeder 11), and taught_topcam still says the top camera (feeder 14)',
    d3.includes('جیب ثبت‌شده (منبع: از نرم‌افزار قدیمی؛ با دوربین بالا آموزش داده نشده)') && !d3.includes('با دوربین بالا: X') && d10.includes('جیب ثبت‌شده (منبع: ناشناخته (brand_new_source)؛') && d11.includes('جیب ثبت‌شده (منبع: نامعلوم؛')
    && d14.includes('جیب آموزش‌دیده با دوربین بالا: X'), [d3, d10, d11].map(x => x.split('\n')[1]).join(' // '));
  h.off();
}
{
  // the datum chip: green only when every taught feeder was compared and is current under a datum that is in force
  const chipOf = async mut => { const t = tableOf(); mut(t); const h = await fresh({ get: t }); await h.page('covReload()'); const m = h.markup('covChips'); const prov = h.text('covProv'); h.off(); return { m, prov }; };
  const green = 'cov-chip cov-chip-ok">هیچ فیدری با دیتوم قدیمی نیست';
  const old = await chipOf(() => {});
  report('the datum chip with one pocket under the old datum (the golden answer): a ⚠ chip naming how many, never the green one', old.m.includes('⚠ ۱ فیدر با دیتوم قدیمی') && !old.m.includes(green));
  const fine = await chipOf(t => { const f = t.feeders.find(x => x.feeder === 20); f.datum_state = 'current'; f.taught_old_datum = false; });
  report('... with every taught pocket current under a datum in force it is the green «هیچ فیدری با دیتوم قدیمی نیست» (the only way to that chip)', fine.m.includes(green));
  const noDatum = await chipOf(t => { t.datum = { id: null, source: null, set: false }; t.feeders.forEach(f => { if (f.taught) { f.datum_state = 'no_datum'; f.taught_old_datum = false; } }); });
  report('... with no datum in force nothing was compared, and the chip says so instead of «no old feeder»; the provenance line says no datum is in force',
    !noDatum.m.includes(green) && noDatum.m.includes('cov-chip cov-chip-warn">دیتومی برقرار نیست؛ دیتوم جیب‌ها سنجیده نشد') && noDatum.prov.includes('دیتومی برقرار نیست، پس سازگاری دیتوم هیچ جیبی سنجیده نشد'), noDatum.m);
  const notSet = await chipOf(t => { t.datum = { id: 'D1', source: 'switch_home', set: false }; t.feeders.forEach(f => { if (f.taught) { f.datum_state = 'current'; f.taught_old_datum = false; } }); });
  report('... a datum with an id that is not yet set is not green either, and the provenance says it is not established yet', !notSet.m.includes(green) && notSet.prov.includes('— هنوز برقرار نشده'), notSet.m);
  const none = await chipOf(t => { t.feeders.forEach(f => { f.taught = false; f.datum_state = ''; f.taught_old_datum = false; }); });
  report('... with no feeder taught the chip says none was taught and the datum was not compared (not green)', !none.m.includes(green) && none.m.includes('هیچ فیدری آموزش داده نشده؛ دیتوم سنجیده نشد'), none.m);
  const noFile = await chipOf(t => { t.feeders_problem = 'feeders.json: unreadable'; t.feeders.forEach(f => { f.taught = null; f.datum_state = ''; }); });
  report('... with the feeders file unreadable it says no pocket\'s datum was compared (not green)', !noFile.m.includes(green) && noFile.m.includes('فایل فیدرها خوانده نشد؛ دیتوم هیچ جیبی سنجیده نشد'), noFile.m);
}
{
  // the order block earns its tick only from offsets somebody measured
  const ordOf = async mut => { const t = tableOf(); mut(t); const h = await fresh({ get: t }); await h.page('covReload()'); const o = h.text('covOrder'); h.off(); return o; };
  const hd = await fresh();
  const DIR = clone(hd.page('COV_DIR_FA'));
  hd.off();
  const measured = await ordOf(t => { t.nozzles[2].offset_state = 'measured'; });
  report('with every nozzle measured (or the reference) the order block ticks: «✓» before the direction and before the agreement with the declared reach, and no bullet and no warning about unmeasured offsets',
    measured.includes('✓ ' + DIR.ascending + '.') && measured.includes('✓ با اعلام صاحب دستگاه هم‌سو است') && !measured.includes('• ') && !measured.includes('آفست این نازل‌ها اندازه‌گیری نشده است'), measured);
  const two = await ordOf(t => { t.nozzles[2].offset_state = 'factory'; t.nozzles[5].offset_state = 'missing'; });
  report('... two unmeasured nozzles are both named in the one warning, each with its own state in Persian (a factory seed, an offset not in the file), and still no ✓',
    !two.includes('✓') && two.includes('⚠ آفست این نازل‌ها اندازه‌گیری نشده است (N۳: کارخانه (اندازه‌گیری نشده)، N۶: آفست در فایل نیست)'), two);
  const mixed = await ordOf(t => { t.order = Object.assign({}, t.order, { state: 'check', direction: 'mixed', crossings: [[1, 2]], declared_agrees: false }); t.nozzles[2].offset_state = 'measured'; });
  report('a «check» order is a ⚠ line whatever the offsets are, and a disagreement with the declared reach is a ⚠ line, never a tick (here every nozzle is measured)',
    mixed.includes('⚠ ' + DIR.mixed + '.') && mixed.includes('⚠ با اعلام صاحب دستگاه نمی‌خواند') && !mixed.includes('✓'), mixed);
}
{
  // a part on a board after the first: the job table counts boards from 1, the CSV keeps the plan's own index beside it
  const a = clone(FIX); a.job.rows[1].board_k = 2; a.job.rows[3].board_k = null;
  const h = await fresh({ post: a });
  setJob(h, JOB);
  await h.page('covReadJob()');
  const rows = rowsOf(h, 'covJobBody');
  report('the job table writes the board from 1 (board_k 0 is «۱», board_k 2 is «۳»), and «—» for a part with no board index', rows[0].split(' | ')[1] === '۱' && rows[1].split(' | ')[1] === '۳' && rows[3].split(' | ')[1] === '—', rows.slice(0, 4).map(r => r.split(' | ')[1]).join(','));
  const dl = captureDownloads(h);
  h.page("covExportCsv('job')");
  const csv = parseCsv(dl()[0].t);
  const bk = csv[0].indexOf('board_k'), bd = csv[0].indexOf('board');
  report('... and the CSV has board_k 0 / 2 / empty beside board 1 / 3 / empty', csv[1][bk] === '0' && csv[1][bd] === '1' && csv[2][bk] === '2' && csv[2][bd] === '3' && csv[4][bk] === '' && csv[4][bd] === '', [csv[1][bk], csv[1][bd], csv[2][bk], csv[2][bd], csv[4][bk], csv[4][bd]].join(','));
  h.off();
}

// ============================== 5. the job: the plan, the rows, the filter, the staleness ==============================
{
  const h = await fresh();
  await h.page('covReload()');
  const from = h.requests.length;
  const noJob = await h.page('covReadJob()');
  report('with no job loaded «جدول کار» says so and sends nothing', noJob === false && covReqs(h, from).length === 0 && /کاری بارگذاری نشده است/.test(h.text('covJobOut')));
  setJob(h, JOB);
  const plain = clone(h.page("buildRunPlan({ mode: 'air', batch: 1 })"));
  const cov = clone(h.page("buildRunPlan({ mode: 'air', batch: 1, coverage: true })"));
  report('buildRunPlan refuses the job that holds a declared pair (C1: nozzle 8 on feeder 3), and with the coverage option builds it: the only refusal it leaves out is that one',
    plain.ok === false && plain.problems.length === 1 && plain.problems[0].includes('اعلام صاحب دستگاه') && plain.problems[0].includes('C1') && cov.ok === true && cov.plan.placements.length === 4, JSON.stringify(plain.problems));
  setJob(h, [comp('R1', '0402', 10, 5, 0, 3, 1), comp('R2', '', 20, 5, 0, 3, 8)]);
  const noPkg = clone(h.page("buildRunPlan({ mode: 'air', batch: 1, coverage: true })"));
  report('... every other refusal still stops the plan under the coverage option (a part with no package name), and a job with no board origin',
    noPkg.ok === false && noPkg.problems.some(p => p.includes('نام بسته')) && !noPkg.problems.some(p => p.includes('اعلام صاحب دستگاه'))
    && (() => { setJob(h, JOB, null); const r = clone(h.page("buildRunPlan({ mode: 'air', batch: 1, coverage: true })")); return r.ok === false && r.problems.some(p => p.includes('مبدأ برد')); })());
  setJob(h, JOB, null);
  const from2 = h.requests.length;
  const noOrigin = await h.page('covReadJob()');
  report('a job that cannot be built into a plan (no board origin) sends NOTHING and lists the problems on the card',
    noOrigin === false && covReqs(h, from2).length === 0 && /برنامهٔ اجرا از این کار ساخته نشد و چیزی به سرور فرستاده نشد/.test(h.text('covJobOut')) && /مبدأ برد/.test(h.text('covJobOut')));
  setJob(h, JOB);
  const from3 = h.requests.length;
  const dl = captureDownloads(h);
  const jok = await h.page('covReadJob()');
  const rq = covReqs(h, from3);
  const body = rq.length ? JSON.parse(rq[0].body) : null;
  report('«جدول کار بارگذاری‌شده» sends ONE POST of /api/nozzle/coverage whose body is a run plan in the run check\'s format: v 1, a mode, settings, the job\'s hash, fiducials, the placements and the batches',
    jok === true && rq.length === 1 && rq[0].method === 'POST' && body && body.v === 1 && body.mode === 'air' && body.placements.length === 4 && Array.isArray(body.batches) && /^[0-9a-f]{64}$/.test(body.job.sha256) && body.settings.pause_each === true && 'fiducials' in body, JSON.stringify(rq.map(r => r.body)).slice(0, 200));
  // The run id is a random base-36 string (journalUid) and could contain the letters g and x by chance, which made this check fail about one run in twenty; it is taken out before the words are looked for.
  report('... a placement carries exactly idx, board_k, ref, pkg, side, feeder, nozzle, x_mm, y_mm, rot_deg, and no gantry position anywhere in the body: the server works every one out',
    body.placements.every(p => JSON.stringify(Object.keys(p)) === JSON.stringify(['idx', 'board_k', 'ref', 'pkg', 'side', 'feeder', 'nozzle', 'x_mm', 'y_mm', 'rot_deg'])) && !/gantry|gx|gy|margin|in_limits/i.test(rq[0].body.replace(/"run_uid":"[^"]*"/, ''))
    && body.placements[2].ref === 'C1' && body.placements[2].nozzle === 8 && body.placements[2].feeder === 3);
  report('... and the exact same plan the page would send to the run check (buildRunPlan, run_uid and the coverage option aside)',
    (() => { const b = clone(h.page("buildRunPlan({ mode: 'air', batch: 1, coverage: true, run_uid: " + JSON.stringify(body.run_uid) + ' })')).plan; return JSON.stringify(b) === JSON.stringify(body); })());
  const j = FIX.job;
  const out = h.text('covJobOut');
  report('the job line gives the part count, the counts (ok 3, out 1, declared 1, blank 3) and says every part has two legs',
    out.includes('۸ قطعه') && out.includes('می‌رسد ۳، بیرون از حد ۱، اعلام صاحب دستگاه ۱، نامعلوم ۳') && out.includes('دو جای') && /tpv-warn/.test(h.cls('covJobOut')), out);
  const trs = s => [...h.markup(s).matchAll(/<tr>([\s\S]*?)<\/tr>/g)].map(m => textOf(m[1].replace(/<\/td>/g, ' | ')));
  const rows = trs('covJobBody');
  report('the job table has 8 rows, one per part, with the ref, the board, the feeder, the nozzle, the state with its mark, and the pick and place points with their margins',
    rows.length === 8 && rows[0].startsWith('R1 | ۱ | F۳ | N۱ | ✓ می‌رسد | ۱۸۷٫۵ ، ۴۳٫۲۵ | ۲۳٫۲۵ | ۱۱۷٫۵ ، ۱۲۳٫۲۵ | ۹۷٫۵ |') && rows[4].includes('✗ بیرون از حد') && rows[4].includes('۶۶۵٫۲۵ ، ۱۲۳٫۳ | -۵٫۲۵'), rows[0] + ' // ' + rows[4]);
  report('... a declared part shows ⛔ and its numbers, a part whose feeder is not taught says why on the pick leg and still has its place leg, an unfitted nozzle and a bottom-side part say why on both',
    rows[2].includes('⛔ اعلام: نمی‌رسد') && rows[2].includes('-۲۶٫۵') && rows[3].includes('جای جیب این فیدر آموزش داده نشده') && rows[3].includes('۱۱۵٫۲۵ ، ۱۴۳٫۳') && rows[5].split('|').filter(s => s.includes('این نازل روی دستگاه نصب نیست')).length === 2
    && rows[6].split('|').filter(s => s.includes('قطعهٔ لایهٔ پایین است')).length === 2, rows[3] + ' // ' + rows[5]);
  const nrows = trs('covJobNozzleBody');
  report('the per-nozzle job table lists the nozzles the job uses (1, 2, 4, 8, 9) with their counts and smallest margins',
    nrows.length === 5 && nrows[0].startsWith('N۱ | ۳ | ۲ | ۰ | ۰ | ۱ | ۶۷٫۵ | ۰ |') && nrows[1].startsWith('N۲ | ۲ | ۰ | ۱ | ۰ | ۱ | -۵٫۲۵ | ۲۳٫۳ |') && nrows[4].startsWith('N۹ | ۱ | ۰ | ۰ | ۰ | ۱ | — | — |'), nrows.join(' // '));
  const filt = f => { h.page(`covSetFilter(${JSON.stringify(f)})`); return trs('covJobBody').length; };
  report('the filter: all 8, «problems» 5, «out» 1, «declared» 1, «blank» 3; a value that is not a filter is «all»',
    filt('problems') === 5 && filt('out') === 1 && filt('declared') === 1 && filt('blank') === 3 && filt('all') === 8 && filt('nonsense') === 8 && h.page('COV.filter') === 'all');
  report('the matrix part of a POST answer is drawn as the table\'s (640 cells), so the card needs no second read', buttonsOf(h.markup('covBody')).length === 640);

  // ---- export of the parts ----
  const a = captureDownloads(h);
  const pre = h.requests.length;
  const jcsv = h.page("covExportCsv('job')");
  const files = a();
  const JC = h.page('COV_JOB_COLS');
  const parsed = files.length ? parseCsv(files[0].t) : [];
  report('the parts CSV: one download named nozzle-coverage-job-<stamp>.csv (text/csv), a BOM, CRLF, a header of the job columns, and one row per part',
    jcsv === true && files.length === 1 && /^nozzle-coverage-job-\d{8}T\d{6}\.csv$/.test(files[0].n) && files[0].m === 'text/csv;charset=utf-8' && files[0].t.charCodeAt(0) === 0xFEFF && files[0].t.endsWith('\r\n') && !/[^\r]\n/.test(files[0].t.replace(/"[^"]*"/g, ''))
    && JSON.stringify(parsed[0]) === JSON.stringify(JC) && parsed.length === 9 && parsed.slice(1).every(r => r.length === JC.length), JSON.stringify(parsed[0]));
  const ix = k => JC.indexOf(k);
  report('... each row equals the server\'s own row for that part (the refs, the legs, the margins, the edges, the in-limits flags), blank where the server said null, in ASCII digits with a point',
    j.rows.every((r, i) => ['idx', 'ref', 'board_k', 'side', 'feeder', 'nozzle', 'state', 'pick_blank', 'place_blank', 'pick_datum', 'pick_gx', 'pick_gy', 'pick_margin_mm', 'pick_edge', 'pick_in_limits', 'place_x', 'place_y', 'place_gx', 'place_gy', 'place_margin_mm', 'place_edge', 'place_in_limits'].every(k => parsed[i + 1][ix(k)] === wantCsv(r[k])))
    && parsed[1][ix('pick_gx')] === '187.5' && parsed[5][ix('place_margin_mm')] === '-5.25' && parsed[4][ix('pick_gx')] === '' && !/[۰-۹٫]/.test(files[0].t), parsed[1].join('|'));
  report('... the board is counted from 1 as the rest of the page counts it (board 1 is the plan\'s board_k 0), and board_k, the plan\'s own index from 0, is kept beside it: every row has board = board_k + 1',
    j.rows.every((r, i) => parsed[i + 1][ix('board_k')] === String(r.board_k) && parsed[i + 1][ix('board')] === String(r.board_k + 1)) && parsed[1][ix('board')] === '1' && parsed[1][ix('board_k')] === '0');
  report('... the offset_state column is the nozzle\'s provenance (reference / measured / factory), and a ref that starts with = is written with an apostrophe so a spreadsheet does not read it as a formula (the server\'s part 7 is «=R9»)',
    parsed[1][ix('offset_state')] === 'reference' && parsed[2][ix('offset_state')] === 'measured' && parsed[6][ix('offset_state')] === '' && parsed[8][ix('ref')] === "'=R9");
  report('the export sent nothing: no request was made by it', h.requests.length === pre);
  const jsonOk = h.page('covExportJson()');
  const jf = a();
  const jo = JSON.parse(jf[1].t);
  report('the JSON export: one download named nozzle-coverage-<stamp>.json (application/json), kind nozzle_coverage_export, a prediction, a note that says so and that a cell inside the limits is not safe',
    jsonOk === true && jf.length === 2 && /^nozzle-coverage-\d{8}T\d{6}\.json$/.test(jf[1].n) && jf[1].m === 'application/json;charset=utf-8' && jo.kind === 'nozzle_coverage_export' && jo.v === 1 && jo.prediction === true
    && /PREDICTION/.test(jo.note) && /not a safety function/.test(jo.note) && /is not safe/.test(jo.note) && !Number.isNaN(Date.parse(jo.exported_at)));
  report('... it holds the limits, the datum, the calibration with top_link\'s source, the declared reach, the counts, the nozzles with their provenance, the per-nozzle summary, the order, the 640 cells and the 8 parts, with the column lists',
    JSON.stringify(jo.limits) === JSON.stringify(FIX.limits) && jo.calibration.top_link.source_kind === 'imprint' && jo.declared_reach.length === 4 && jo.counts.ok === 75 && jo.nozzles[2].offset_state === 'factory' && jo.per_nozzle.length === 8 && jo.order.direction === 'ascending'
    && jo.cells.length === 640 && JSON.stringify(jo.cell_columns) === JSON.stringify(h.page('COV_CELL_COLS')) && jo.job.rows.length === 8 && JSON.stringify(jo.job.columns) === JSON.stringify(JC) && jo.job.counts.ok === 3 && jo.job.parts === 8);
  report('the JSON\'s parts are the CSV\'s parts: field for field (a CSV field reads back as the JSON value written as text), and the JSON keeps «=R9» as it was written',
    jo.job.rows.every((r, i) => JC.every((k, c) => parsed[i + 1][c] === wantCsv(r[k]))) && jo.job.rows[7].ref === '=R9' && jo.job.rows.every(r => Object.keys(r).length === JC.length));

  h.page("COV.at = 'read-later'");
  const jsonT = h.page('covExportJson()');
  const joT = JSON.parse(a()[a().length - 1].t);
  report('the JSON says when the table was read (read_at) and, apart from it, when the job part was worked out (job_read_at): a table read made after the job does not move the job\'s time',
    jsonT === true && joT.read_at === 'read-later' && joT.job_read_at === h.page('COV.jobAt') && joT.job_read_at !== '' && joT.job_read_at !== 'read-later');

  // ---- staleness ----
  h.page("components[0].x = 11");
  h.page('covRender()');
  const dl2 = captureDownloads(h);
  const staleCsv = h.page("covExportCsv('job')");
  report('after the job changes, the parts are STALE: the card says the job changed after this table and shows neither rows nor the per-nozzle lines; the parts CSV is refused with that said, no download',
    /بعد از این جدول عوض شده است/.test(h.text('covJobOut')) && h.markup('covJobBody') === '' && h.markup('covJobNozzleBody') === '' && staleCsv === false && dl2().length === 0 && /صادر نمی‌شود/.test(h.text('covOut')));
  const staleJson = JSON.parse((h.page('covExportJson()'), dl2()[0].t));
  report('... the JSON export then leaves the job out (job null) and still exports the table (640 cells): a stale part is never exported as current',
    staleJson.job === null && staleJson.cells.length === 640 && h.page('covJobRows().length') === 0);
  h.page('components[0].x = 10');
  h.page('covRender()');
  report('... and the same job again is current again (the key is the job, not a timestamp): the rows are back', trs('covJobBody').length === 8);
  h.page('fidResult = { changed: true }');
  h.page('covRender()');
  report('... a fiducial read made after the table makes it stale too (the plan\'s corrections are part of the key)', /بعد از این جدول عوض شده است/.test(h.text('covJobOut')) && h.markup('covJobBody') === '');
  h.page('fidResult = null');
  h.page('covRender()');
  const again = await h.page('covReadJob()');
  report('pressing «جدول کار» again reads again (a new POST) and the rows are current', again === true && trs('covJobBody').length === 8 && covReqs(h).filter(r => r.method === 'POST').length === 2);
  h.off();
}

// ============================== 6. the job part: cut lists, hostile refs, the row cap ==============================
{
  const mk = rows => { const a = clone(FIX); a.job.rows = rows; a.job.rows_shown = rows.length; a.job.parts = rows.length; return a; };
  const base = FIX.job.rows[0];
  const names = ['=HYPERLINK("http://x/")', '+SUM(1,2)', '-1', '@cmd', 'R1,2', 'line1\nline2', '<b>x</b>', "it's", '\tTAB', 'plain'];
  const rows = names.map((ref, i) => Object.assign(clone(base), { idx: i, ref }));
  const h = await fresh({ post: mk(rows) });
  await h.page('covReload()');
  setJob(h, JOB);
  await h.page('covReadJob()');
  const dl = captureDownloads(h);
  h.page("covExportCsv('job')");
  const f = dl();
  const parsed = parseCsv(f[0].t);
  const ri = parsed[0].indexOf('ref');
  report('hostile part names in a CSV: a name starting with = + - @ or a tab gets an apostrophe, a name with a comma, a quote or a line break is quoted (the quote doubled), and every row still has the right number of fields',
    parsed.length === 11 && parsed.slice(1).every(r => r.length === parsed[0].length) && parsed.slice(1).map(r => r[ri]).join('\u0001') === names.map(wantCsv).join('\u0001')
    && f[0].t.includes('"\'=HYPERLINK(""http://x/"")"') && f[0].t.includes('"R1,2"') && f[0].t.includes('"line1\nline2"'), parsed.slice(1).map(r => r[ri]).join(' | '));
  h.page('covExportJson()');
  const jo = JSON.parse(dl()[1].t);
  report('... the JSON keeps every name exactly as the server sent it (a JSON file is not a spreadsheet: no apostrophe)', jo.job.rows.map(r => r.ref).join('\u0001') === names.join('\u0001'));
  const body = h.markup('covJobBody');
  report('... and in the job table a name is escaped: «<b>x</b>» is shown as text, never as markup', body.includes('&lt;b&gt;x&lt;/b&gt;') && !body.includes('<b>x</b>') && body.includes('it&#39;s'));
  h.off();
}
{
  const many = n => { const a = clone(FIX); a.job.rows = Array.from({ length: n }, (_, i) => Object.assign(clone(FIX.job.rows[0]), { idx: i, ref: 'P' + i })); a.job.rows_shown = n; a.job.parts = n; return a; };
  const h = await fresh({ post: many(500) });
  setJob(h, JOB);
  await h.page('covReadJob()');
  const shown = (h.markup('covJobBody').match(/<tr>/g) || []).length;
  const dl = captureDownloads(h);
  h.page("covExportCsv('job')");
  report('a job of 500 parts draws the first 300 rows (the card says so) and the CSV and the JSON carry all 500 (the export is not the screen)',
    shown === 300 && /در جدول ۳۰۰ ردیف اول از ۵۰۰ نشان داده می‌شود/.test(h.text('covJobOut')) && parseCsv(dl()[0].t).length === 501 && (h.page('covExportJson()'), JSON.parse(dl()[1].t).job.rows.length === 500));
  h.off();
}
{
  const a = clone(FIX); a.job.rows_truncated = true; a.job.rows_shown = 8; a.job.parts = 2300;
  const h = await fresh({ post: a });
  setJob(h, JOB);
  await h.page('covReadJob()');
  report('when the server cut the list of parts (rows_truncated) the card says how many it listed and that the counts are for all the parts, and the export says the same in its JSON',
    /سرور فقط ۸ قطعهٔ اول را فهرست کرد؛ شمارش‌های بالا برای همهٔ قطعه‌هاست/.test(h.text('covJobOut')) && /۲٬?۳۰۰ قطعه|2300|۲۳۰۰ قطعه/.test(h.text('covJobOut')));
  const dl = captureDownloads(h);
  h.page('covExportJson()');
  const jo = JSON.parse(dl()[0].t);
  report('... the JSON says rows_truncated true and rows_shown 8 of 2300 parts', jo.job.rows_truncated === true && jo.job.rows_shown === 8 && jo.job.parts === 2300);
  h.off();
}

// ============================== 7. the table's exports: the same rows as CSV and JSON ==============================
{
  const h = await fresh();
  await h.page('covReload()');
  const dl = captureDownloads(h);
  const pre = h.requests.length;
  h.page("covExportCsv('cells')");
  h.page('covExportJson()');
  const [fc, fj] = dl();
  report('the cells CSV and the JSON are two downloads, named nozzle-coverage-cells-<stamp>.csv and nozzle-coverage-<stamp>.json, the first text/csv with a BOM',
    /^nozzle-coverage-cells-\d{8}T\d{6}\.csv$/.test(fc.n) && fc.m === 'text/csv;charset=utf-8' && fc.t.charCodeAt(0) === 0xFEFF && /^nozzle-coverage-\d{8}T\d{6}\.json$/.test(fj.n) && fj.m === 'application/json;charset=utf-8');
  const CC = h.page('COV_CELL_COLS');
  const csv = parseCsv(fc.t);
  const jo = JSON.parse(fj.t);
  report('the cells CSV has the header of the cell columns, 640 rows and no row with a different number of fields; it uses CRLF',
    JSON.stringify(csv[0]) === JSON.stringify(CC) && csv.length === 641 && csv.every(r => r.length === CC.length) && fc.t.endsWith('\r\n') && !/[^\r]\n/.test(fc.t), String(csv.length));
  report('... the columns say who, what and on what rests it: feeder, nozzle, state, blank, declared, agreement, gantry_x_mm, gantry_y_mm, margin_mm, margin_edge, in_limits, the feeder\'s pocket and datum, the nozzle\'s offset provenance, the tip, top_link and its source kind',
    ['feeder', 'nozzle', 'state', 'blank', 'declared', 'agreement', 'gantry_x_mm', 'gantry_y_mm', 'margin_mm', 'margin_edge', 'in_limits', 'feeder_taught', 'feeder_enabled', 'feeder_x_mm', 'feeder_y_mm', 'feeder_xy_source', 'feeder_datum_id', 'feeder_datum_state', 'feeder_taught_old_datum',
      'offset_state', 'offset_x_mm', 'offset_y_mm', 'offset_source', 'tip_dx_mm', 'tip_dy_mm', 'top_link_x_mm', 'top_link_y_mm', 'top_link_source_kind', 'top_link_source'].every(c => CC.includes(c)));
  const ci = k => CC.indexOf(k);
  const badSrv = FIX.cells.filter((c, i) => {
    const r = csv[i + 1];
    const f = FIX.feeders.find(x => x.feeder === c.feeder), z = FIX.nozzles.find(x => x.nozzle === c.nozzle);
    return r[ci('feeder')] !== String(c.feeder) || r[ci('nozzle')] !== String(c.nozzle) || r[ci('state')] !== c.state || r[ci('blank')] !== c.blank || r[ci('declared')] !== String(c.declared) || r[ci('agreement')] !== c.agreement
      || r[ci('gantry_x_mm')] !== wantCsv(c.gx) || r[ci('gantry_y_mm')] !== wantCsv(c.gy) || r[ci('margin_mm')] !== wantCsv(c.margin_mm) || r[ci('margin_edge')] !== wantCsv(c.margin_edge) || r[ci('in_limits')] !== wantCsv(c.in_limits)
      || r[ci('violations')] !== c.violations.join(' ') || r[ci('feeder_taught')] !== wantCsv(f.taught) || r[ci('feeder_enabled')] !== wantCsv(f.enabled) || r[ci('feeder_xy_source')] !== wantCsv(f.xy_source) || r[ci('feeder_x_mm')] !== wantCsv(f.x_mm) || r[ci('feeder_datum_state')] !== f.datum_state || r[ci('feeder_taught_old_datum')] !== wantCsv(f.taught_old_datum)
      || r[ci('offset_state')] !== z.offset_state || r[ci('offset_x_mm')] !== wantCsv(z.offset_x_mm) || r[ci('tip_dx_mm')] !== wantCsv(z.tip_dx_mm) || r[ci('top_link_source_kind')] !== 'imprint' || r[ci('top_link_source')] !== 'imprint, top camera 2026-11-10 09:00';
  });
  report('every one of the 640 CSV rows equals the SERVER\'s own cell, its feeder\'s row and its nozzle\'s row (state, blank reason, G, margin, limit, in-limits, pocket, datum state, offset provenance, tip, top_link), blank where the server said null',
    badSrv.length === 0, badSrv.slice(0, 3).map(c => `${c.feeder}/${c.nozzle}`).join(','));
  report('hand-checked rows: feeder 3 nozzle 1 reads «3,1,ok,,false,,187.5,43.25,23.25,y_min,true,…», feeder 1 nozzle 8 is declared with G -66.5 and 203.3, feeder 5 nozzle 1 is blank/feeder_not_taught with no number, feeder 14 nozzle 1 stands exactly on the low Y limit (margin 0, not -0)',
    csv[(3 - 1) * 8 + 1].slice(0, 11).join(',') === '3,1,ok,,false,,187.5,43.25,23.25,y_min,true' && csv[(1 - 1) * 8 + 8].slice(0, 9).join(',') === '1,8,declared,,true,agrees,-66.5,203.3,-86.5'
    && csv[(5 - 1) * 8 + 1].slice(0, 11).join(',') === '5,1,blank,feeder_not_taught,false,,,,,,' && csv[(14 - 1) * 8 + 1][ci('margin_mm')] === '0' && !/(^|,)-0(,|\r)/.test(fc.t));
  report('digits in both files are ASCII with a point: no Persian digit and no Persian decimal point anywhere in the CSV or the JSON', !/[۰-۹٫]/.test(fc.t) && !/[۰-۹٫]/.test(fj.t));
  report('the JSON is the same rows: 640 cells with exactly the CSV\'s columns, the same values field for field (the JSON value written as a CSV field is the CSV field), the same order',
    jo.cells.length === 640 && jo.cells.every((r, i) => JSON.stringify(Object.keys(r)) === JSON.stringify(CC) && CC.every((k, c) => csv[i + 1][c] === wantCsv(r[k]))));
  report('... and the JSON\'s values are the server\'s (G, margin, state of each cell against the golden answer)', jo.cells.every((r, i) => { const c = FIX.cells[i]; return r.gantry_x_mm === c.gx && r.gantry_y_mm === c.gy && r.margin_mm === c.margin_mm && r.state === c.state && r.in_limits === c.in_limits; }));
  report('a table export has no job part (job null) when no job was read', jo.job === null && !('rows' in jo));
  report('the exports sent nothing', h.requests.length === pre);
  report('what the status line says after an export: how many rows, that every number is a prediction, and that nothing moved', /خروجی JSON ساخته شد \(۶۴۰ خانه؛ هر عدد پیش‌بینی است\)/.test(h.text('covOut')) && h.text('covOut').includes('هیچ حرکتی انجام نشد'));
  h.page("covExportCsv('cells')");
  report('... and for the CSV the row count', /خروجی CSV با ۶۴۰ ردیف ساخته شد/.test(h.text('covOut')));
  report('a job CSV with no job read is refused with a message and makes no download', (() => { const n = dl().length; const r = h.page("covExportCsv('job')"); return r === false && dl().length === n && /اول «جدول کار بارگذاری‌شده» را بزنید/.test(h.text('covOut')); })());

  // the CSV writer, field by field
  const f = v => h.page(`covCsvField(${JSON.stringify(v)})`);
  const fn = e => h.page(`covCsvField(${e})`);
  report('covCsvField: null and undefined are empty, booleans are true and false, a number has a point and at most six decimals, -0 and a hair below zero are 0, NaN and infinity are empty',
    f(null) === '' && fn('undefined') === '' && fn('true') === 'true' && fn('false') === 'false' && fn('0.30000000000000004') === '0.3' && fn('187.5') === '187.5' && fn('-5.25') === '-5.25' && fn('-0') === '0' && fn('-1e-9') === '0' && fn('1e-7') === '0' && fn('NaN') === '' && fn('Infinity') === '' && fn('1234567.1234567') === '1234567.123457');
  report('... a text: an apostrophe before = + - @ tab and CR, quotes around a comma, a quote (doubled), a CR or an LF, plain text left alone, Persian text left alone',
    f('=1+1') === "'=1+1" && f('+1') === "'+1" && f('-x') === "'-x" && f('@x') === "'@x" && f('\tx') === "'\tx" && f('a,b') === '"a,b"' && f('a"b') === '"a""b"' && f('l1\nl2') === '"l1\nl2"' && f('=A1,B1') === '"\'=A1,B1"' && f('plain') === 'plain' && f('نازل') === 'نازل' && f('') === '');
  h.off();
}

// ============================== 8. a table that is not the happy one ==============================
{
  // the calibration unreadable: every cell blank with a reason, no number, the page says why and keeps the cells honest
  const t = tableOf();
  t.calibration = { problem: 'calib_unreadable', why: 'Calibration file unreadable: bad JSON', missing: false, frame: '', top_link_missing: false, top_link: null };
  t.cells = t.cells.map(c => Object.assign({}, c, { state: c.declared ? 'declared' : 'blank', blank: 'calib_unreadable', gx: null, gy: null, margin_mm: null, margin_edge: null, in_limits: null, violations: [], agreement: c.declared ? 'unknown' : '' }));
  t.nozzles = t.nozzles.map(z => Object.assign({}, z, { offset_state: 'unavailable', offset_x_mm: null, offset_y_mm: null, tip_dx_mm: null, tip_dy_mm: null, blank: 'calib_unreadable' }));
  t.counts = Object.assign({}, t.counts, { ok: 0, out: 0, declared: 26, not_taught: 0, no_data: 614 });
  const h = await fresh({ get: t });
  await h.page('covReload()');
  const b = buttonsOf(h.markup('covBody'));
  report('with the calibration unreadable no cell has a number: a «؟» (the reason is in its title) or the declared ⛔; the status line is a warning and the provenance says why in the reader\'s own words, and that no gantry position was worked out',
    b.length === 640 && b.filter(x => x.state === 'blank').every(x => x.text === '؟' && x.title.includes('فایل کالیبراسیون نازل خوانده نشد')) && b.filter(x => x.state === 'declared').length === 26 && !b.some(x => x.state === 'ok' || x.state === 'out')
    && /tpv-warn/.test(h.cls('covOut')) && h.text('covProv').includes('فایل کالیبراسیون نازل خوانده نشد (Calibration file unreadable: bad JSON)؛ هیچ جای گانتری حساب نشد.')
    && h.markup('covChips').includes('top_link: نامعلوم') && h.markup('covChips').includes('نامعلوم (کالیبراسیون خوانده نشد)'), h.text('covProv'));
  report('... the nozzle table shows «نامعلوم» for the offset and the tip, with the reason', h.markup('covNozzleBody').includes('نامعلوم (فایل کالیبراسیون نازل خوانده نشد)'));
  h.page('covPick(3, 1)');
  report('... and a click on such a cell says no gantry point was worked out and gives the reason', /جای گانتری حساب نشد: فایل کالیبراسیون نازل خوانده نشد\./.test(h.text('covDetail')));
  const dl = captureDownloads(h);
  h.page("covExportCsv('cells')");
  const csv = parseCsv(dl()[0].t);
  const ci = csv[0].indexOf('gantry_x_mm');
  report('the export of such a table has an empty G for every cell and the reason in the blank column (no number is invented)', csv.slice(1).every(r => r[ci] === '') && csv[1][csv[0].indexOf('blank')] === 'calib_unreadable');
  h.off();
}
{
  // an unknown code from a newer server is shown as the code, never as undefined
  const t = tableOf();
  t.cells[0] = Object.assign({}, t.cells[0], { state: 'blank', blank: 'brand_new_reason', gx: null, gy: null, margin_mm: null, margin_edge: null, in_limits: null });
  t.nozzles[0] = Object.assign({}, t.nozzles[0], { offset_state: 'brand_new_state' });
  const h = await fresh({ get: t });
  await h.page('covReload()');
  const b = buttonsOf(h.markup('covBody'))[0];
  report('a blank reason or an offset state the page has no Persian for is shown as the code itself («نامعلوم (…)»), never as undefined, and nothing throws',
    b.title.includes('نامعلوم (brand_new_reason)') && h.markup('covChips').includes('N۱: brand_new_state') && !/undefined|NaN/.test(h.markup('covBody') + h.markup('covNozzleBody') + h.markup('covChips') + h.text('covDetail')) && h.errors.length === 0);
  h.off();
}
{
  // a table with no taught feeder file: feeders_problem is shown and the untaught count is not claimed
  const t = tableOf();
  t.feeders_problem = 'feeders.json: unreadable';
  t.counts.feeders_untaught = null;
  t.feeders = t.feeders.map(f => Object.assign({}, f, { taught: null, datum_state: '' }));
  const h = await fresh({ get: t });
  await h.page('covReload()');
  report('a feeders file that cannot be read is said so (the reader\'s words), no feeder is called untaught, and the badge says the file was not read',
    h.text('covProv').includes('⚠ فایل فیدرها (feeders.json) خوانده نشد: feeders.json: unreadable') && (h.markup('covBody').match(/فایل فیدرها خوانده نشد/g) || []).length === 80 && !/و [۰-۹]+ نه/.test(h.text('covOut')) && !h.markup('covBody').includes('آموزش‌نداده'));
  h.off();
}
{
  // one nozzle only / no tips: the order block does not pretend
  const t = tableOf();
  t.order = { state: 'unknown', direction: 'single', nozzles: [{ nozzle: 1, tip_dx_mm: 12.5, tip_dy_mm: -3.25, gap_mm: null }], by_tip_x: [1], crossings: [], gap_min_mm: null, gap_max_mm: null, gap_median_mm: null, declared_agrees: null, unplaced: [2, 3] };
  const h = await fresh({ get: t });
  await h.page('covReload()');
  const o = h.text('covOrder');
  report('the order block with fewer than two nozzles that have a tip says it needs two, lists the unplaced ones, and is still «display only»',
    o.includes('برای سنجیدن ترتیب دست‌کم دو نازل') && o.includes('N۲، N۳') && o.includes('فقط نمایش است'), o);
  const t2 = tableOf();
  t2.order = { state: 'check', direction: 'mixed', nozzles: FIX.order.nozzles, by_tip_x: [2, 1, 3, 4, 5, 6, 7, 8], crossings: [[1, 2]], gap_min_mm: -5, gap_max_mm: 40, gap_median_mm: 22, declared_agrees: false, unplaced: [] };
  const h2 = await fresh({ get: t2 });
  await h2.page('covReload()');
  const o2 = h2.text('covOrder');
  report('a mixed order is a ⚠ with the crossing pairs named, a disagreement with the owner\'s declared reach is said, the block turns to a warning — and nothing is blocked by it (the 640 cells are still drawn)',
    o2.includes('⚠ ' + h2.page('COV_DIR_FA.mixed')) && o2.includes('⚠ جفت‌هایی که خلاف جهت کلی می‌روند: N۱ و N۲') && o2.includes('⚠ با اعلام صاحب دستگاه نمی‌خواند') && /tpv-warn/.test(h2.cls('covOrder')) && buttonsOf(h2.markup('covBody')).length === 640);
  h.off(); h2.off();
}

// ============================== 9. failure: refusals, lost answers, foreign bodies, STOP, a second press ==============================
{
  const h = await fresh();
  const codes = ['run_busy', ...routeCodes];
  const bad = [];
  for (const code of codes) {
    h.cov.get = { error: 'server words for ' + code, code };
    const from = h.requests.length;
    const ok = await h.page('covReload()');
    const t = h.text('covOut');
    // run_busy has the card's own words (nothing needs stopping: the table is just not served while a run runs); every coverage_* code has the shared text.
    const want = code === 'run_busy' ? h.page('COV_BUSY_FA') : h.page(`REFUSAL_CODE_FA.${code}`);
    const generic = h.page('REFUSAL_CODE_FA.run_busy');
    if (ok !== false || !t.includes(want) || !t.includes('server words for ' + code) || covReqs(h, from).length !== 1 || (code === 'run_busy' && t.includes(generic)) || (h.page('COV.busy') === true) !== (code === 'run_busy')
      || (code === 'run_busy' ? !/tpv-warn/.test(h.cls('covOut')) : !/tpv-bad/.test(h.cls('covOut')))) bad.push(code);
  }
  report('a refusal from the server (each coverage_* code and run_busy) is answered with its Persian text and the server\'s own words, a failed read, one request each; run_busy says in the card\'s own words that nothing needs stopping (not the generic text that tells the person to pause or press STOP), as a warning, not an error',
    bad.length === 0, bad.join(','));
  report('... with nothing read before, the card has no table to keep: no cell is drawn, and the status line is the refusal, in the «bad» colour', buttonsOf(h.markup('covBody')).length === 0 && /tpv-bad/.test(h.cls('covOut')));
  h.cov.get = tableOf();
  await h.page('covReload()');
  const n0 = buttonsOf(h.markup('covBody')).length;
  const kept = h.page('COV.answer');
  h.cov.get = { error: 'busy', code: 'run_busy' };
  await h.page('covReload()');
  report('a refusal after a good read KEEPS what was read (640 cells still drawn) and says it may be stale; the old answer is the same object',
    n0 === 640 && buttonsOf(h.markup('covBody')).length === 640 && h.page('COV.answer') !== null && h.text('covOut').includes('نگه داشته شد و ممکن است کهنه باشد') && h.text('covOut').includes(h.page('COV_BUSY_FA')) && h.page('COV.answer.counts.ok') === 75 && kept !== null);
  h.cov.get = tableOf();
  await h.page('covReload()');
  report('... and the next good read clears the busy mark and its text: the status line no longer says the run holds the table', h.page('COV.busy') === false && h.page('COV.problem') === '' && !h.text('covOut').includes(h.page('COV_BUSY_FA')));
  h.cov.get = () => ({ throws: true });
  await h.page('covReload()');
  report('a lost request (the network) is said so, keeps the table and sends nothing else', h.text('covOut').includes('جواب سرور نرسید') && h.text('covOut').includes('نگه داشته شد') && buttonsOf(h.markup('covBody')).length === 640);
  h.cov.get = () => ({ garbage: true, body: {} });
  await h.page('covReload()');
  report('an answer that is not JSON is not taken for the table', h.text('covOut').includes('جواب سرور خوانده نشد') && buttonsOf(h.markup('covBody')).length === 640 && h.page('COV.answer.counts.ok') === 75);
  const foreign = [['says it moved something', { motion: true }], ['says it wrote something', { written: true }], ['is not a prediction', { prediction: false }], ['has another kind', { kind: 'tip_preview' }], ['has no cells', { cells: null }],
    ['has no counts', { counts: null }], ['is not ok', { ok: false }], ['has no limits', { limits: null }]];
  const bad2 = [];
  for (const [what, over] of foreign) {
    h.cov.get = Object.assign(tableOf(), over);
    const ok = await h.page('covReload()');
    if (ok !== false || !h.text('covOut').includes('جواب این جدول نبود') || h.page('COV.answer.counts.ok') !== 75) bad2.push(what);
  }
  report('a body that says it moved or wrote something, is not a prediction, has another kind or lacks the table is NOT taken for the table (8 cases), and what was read before is kept', bad2.length === 0, bad2.join(' | '));
  h.cov.get = Object.assign(tableOf(), { cells: [] });
  h.cov.post = tableOf();
  setJob(h, JOB);
  const okJob = await h.page('covReadJob()');
  report('a POST answered with a table and no job part is not taken for the job\'s answer', okJob === false && h.text('covOut').includes('جواب این جدول نبود') && h.page('COV.job') === null);
  h.off();
}
{
  // STOP aborts the read; a second press is refused, not queued
  const h = await fresh({ get: () => ({ hold: true, body: tableOf() }) });
  const from = h.requests.length;
  const p = h.page('covReload()');
  await h.settle();
  const p2 = h.page('covReload()');
  await h.settle();
  report('a second press while a read is in flight is refused (the wait text) and sends no second request; the card is marked busy meanwhile',
    covReqs(h, from).length === 1 && h.text('covOut').includes('خواندن قبلی هنوز جواب نگرفته است؛ صبر کنید.') && h.el('covCard').getAttribute('aria-busy') === 'true');
  h.release();
  const [r1, r2] = await Promise.all([p, p2]);
  report('... both presses end with the one read\'s answer, the table is drawn and the busy mark is cleared', r1 === true && r2 === true && buttonsOf(h.markup('covBody')).length === 640 && h.el('covCard').getAttribute('aria-busy') === 'false' && covReqs(h, from).length === 1);
  h.off();
}
{
  const h = await fresh({ get: () => ({ hold: true, body: tableOf() }) });
  const p = h.page('covReload()');
  await h.settle();
  h.page('abortServerFetches()');
  const r = await p;
  report('STOP (abortServerFetches) ends a read in flight: no table, the card says it was cut by STOP or Disarm and that nothing moved, and the card is not stuck busy',
    r === false && h.text('covOut').includes('خواندن با STOP یا Disarm قطع شد؛ چیزی حرکت نکرد') && h.el('covCard').getAttribute('aria-busy') === 'false' && h.page('COV.loading') === null && h.page('COV.answer') === null);
  h.cov.get = tableOf();
  const r2 = await h.page('covReload()');
  report('... and the next press reads again', r2 === true && buttonsOf(h.markup('covBody')).length === 640);
  h.off();
}

// ============================== 10. the tab opens: draw what is held and read the table again (never the job) ==============================
{
  const h = await fresh();
  const from = h.requests.length;
  await h.page('covShown()');
  report('opening the tab with nothing held reads the table (a GET)', covReqs(h, from).length === 1 && covReqs(h, from)[0].method === 'GET' && buttonsOf(h.markup('covBody')).length === 640);
  setJob(h, JOB);
  await h.page('covReadJob()');
  const from2 = h.requests.length;
  await h.page('covShown()');
  report('opening it again with a job read that is still the page\'s job asks for the TABLE only (a GET): never a second POST of the plan, which is long work on the server\'s one thread (polled for a STOP) while this tab holds the jog buttons; the job\'s rows stay, with the time they were worked out',
    covReqs(h, from2).length === 1 && covReqs(h, from2)[0].method === 'GET' && rowsOf(h, 'covJobBody').length === 8 && /ساعت/.test(h.text('covJobOut')) && h.page('covJobStaleWhy()') === '');
  // a later read of the table that is ANOTHER table: the job part was worked out from the old one
  const moved = tableOf(); moved.calibration.top_link.x_mm = 13.5;
  h.cov.get = moved;
  const from3 = h.requests.length;
  await h.page('covShown()');
  report('... when the table read at opening is another table (top_link moved) the held job part is stale for that reason: not drawn, and the card says it is the TABLE that changed, not the job',
    covReqs(h, from3).length === 1 && covReqs(h, from3)[0].method === 'GET' && h.page('covJobStaleWhy()') === 'table' && rowsOf(h, 'covJobBody').length === 0 && rowsOf(h, 'covJobNozzleBody').length === 0 && h.text('covJobOut') === h.page('COV_STALE_TABLE_FA'));
  const dl = captureDownloads(h);
  const csvStale = h.page("covExportCsv('job')");
  const msg = h.text('covOut');
  h.page('covExportJson()');
  const joStale = JSON.parse(dl()[0].t);
  report('... and its CSV is refused with the table named as the reason (no download), and the JSON leaves the job out and keeps the table (a stale part is never exported as current)',
    csvStale === false && msg.includes('جدول فیدرها بعد از جدول کار عوض شده است و جدول کار صادر نمی‌شود') && dl().length === 1 && joStale.job === null && joStale.cells.length === 640 && joStale.calibration.top_link.x_mm === 13.5);
  // pressing «جدول کار» works the job out against the table as it is now
  const post2 = clone(FIX); post2.calibration.top_link.x_mm = 13.5;
  h.cov.post = post2;
  const from4 = h.requests.length;
  const again = await h.page('covReadJob()');
  report('... pressing «جدول کار بارگذاری‌شده» reads the job again (one POST) and the rows are current again', again === true && covReqs(h, from4).length === 1 && covReqs(h, from4)[0].method === 'POST' && rowsOf(h, 'covJobBody').length === 8 && h.page('covJobStaleWhy()') === '');
  // a read whose answer differs only in what the job does not rest on keeps the job (the cells and counts are functions of what the fingerprint holds)
  const same = tableOf(); same.calibration.top_link.x_mm = 13.5; same.counts = Object.assign({}, same.counts, { ok: same.counts.ok - 1 });
  h.cov.get = same;
  await h.page('covShown()');
  report('... and a later read that differs only in fields the job does not rest on (a count) leaves the job current: the fingerprint is the limits, datum, calibration, declared pairs, nozzles and feeders', h.page('covJobStaleWhy()') === '' && rowsOf(h, 'covJobBody').length === 8);
  // each thing the numbers rest on makes the job stale when a later read finds it different
  const whichStale = [];
  for (const [what, mut] of [['limits', t2 => { t2.limits.x_max = 600; }], ['datum', t2 => { t2.datum = Object.assign({}, t2.datum, { id: 'D9' }); }], ['declared reach', t2 => { t2.declared_reach = t2.declared_reach.slice(1); }],
    ['a nozzle offset', t2 => { t2.nozzles[1].offset_x_mm = 99; }], ['a feeder pocket', t2 => { t2.feeders[2].x_mm = 201; }], ['a feeder switch', t2 => { t2.feeders[2].enabled = false; }], ['the feeders file', t2 => { t2.feeders_problem = 'x'; }]]) {
    const hh = await fresh();
    setJob(hh, JOB);
    await hh.page('covReadJob()');
    const t2 = tableOf(); mut(t2);
    hh.cov.get = t2;
    await hh.page('covShown()');
    if (hh.page('covJobStaleWhy()') !== 'table' || rowsOf(hh, 'covJobBody').length !== 0) whichStale.push(what);
    hh.off();
  }
  report('each of the limits, the datum, the declared pairs, a nozzle\'s offset, a feeder\'s pocket, a feeder\'s switch and the feeders file, found different by a later read, makes the held job part stale (' + whichStale.join(', ') + ' did not)', whichStale.length === 0);
  // the job changing after the table: the other reason, the other text
  h.page("components[0].x = 12");
  const from5 = h.requests.length;
  await h.page('covShown()');
  report('... and once the JOB has changed the tab asks for the table only (a GET), the card says the job changed (not the table), and the old parts are not presented as the job\'s',
    covReqs(h, from5).length === 1 && covReqs(h, from5)[0].method === 'GET' && h.page('covJobStaleWhy()') === 'job' && rowsOf(h, 'covJobBody').length === 0 && h.text('covJobOut') === h.page('COV_STALE_JOB_FA'));
  const reads = covReqs(h).length;
  await h.advance(180000);
  report('and there is still no poll: three minutes of clock later the requests are the ' + reads + ' the owner caused', covReqs(h).length === reads && reads === 7, String(reads));
  report('no uncaught error anywhere, and no request but the card\'s own (the GET and the POST of /api/nozzle/coverage) and the page\'s own background GETs of status and health: nothing to /api/run (but its status), /api/head, /api/gantry, /api/stop',
    h.errors.length === 0 && h.requests.slice(h.bootEnd).every(r => r.path === '/api/nozzle/coverage' || (r.method === 'GET' && ['/api/status', '/api/health', '/api/run/status'].includes(r.path))), uniq(h.requests.slice(h.bootEnd).map(r => r.method + ' ' + r.path)).join(', '));
  h.off();
}
{
  // while the server's run is running or pausing the tab does not ask: the server would refuse (the route is off its busy allowlist) and the refusal is a journal record
  const h = await fresh();
  await h.page('covReload()');
  const n0 = covReqs(h).length;
  const outcomes = [];
  for (const state of ['running', 'pausing']) {
    h.page(`PRD.view = { state: '${state}' }`);
    const r = await h.page('covShown()');
    outcomes.push([state, r, covReqs(h).length - n0, h.page('COV.busy'), h.text('covOut').includes(h.page('COV_BUSY_FA')), buttonsOf(h.markup('covBody')).length, /tpv-warn/.test(h.cls('covOut'))]);
  }
  report('while the run is running or pausing the tab asks nothing (no request at all), keeps the table already read (640 cells), and says in the card\'s own words that the table is not read meanwhile, as a warning',
    outcomes.every(o => o[1] === false && o[2] === 0 && o[3] === true && o[4] === true && o[5] === 640 && o[6] === true), JSON.stringify(outcomes));
  const fromE = h.requests.length;
  await h.page('covReload()');
  report('... an explicit press of «خواندن جدول فیدرها از سرور» still asks (the person asked; the server answers for itself)', covReqs(h, fromE).length === 1 && covReqs(h, fromE)[0].method === 'GET');
  const served = [];
  for (const view of ["{ state: 'paused' }", "{ state: 'idle' }", 'null', "{ state: 'stopped' }"]) {
    h.page(`PRD.view = ${view}`);
    const f = h.requests.length;
    await h.page('covShown()');
    served.push([view, covReqs(h, f).length, covReqs(h, f).length ? covReqs(h, f)[0].method : '', h.page('COV.busy')]);
  }
  report('a PAUSED run (the executor holds, the machine is at rest), an idle or stopped one and no run at all are served: the tab asks (one GET) and the busy mark is cleared',
    served.every(s => s[1] === 1 && s[2] === 'GET' && s[3] === false) && !h.text('covOut').includes(h.page('COV_BUSY_FA')), JSON.stringify(served));
  h.off();
}

// ============================== 11. the real download, with the browser's pieces stood in ==============================
{
  const h = await fresh();
  await h.page('covReload()');
  h.page(`globalThis.__made = []; globalThis.Blob = class { constructor(parts, opts) { this.parts = parts; this.type = opts && opts.type; } };
    globalThis.URL = { createObjectURL: b => { __made.push({ text: b.parts.join(''), type: b.type }); return 'blob:cov'; } };`);
  const ok = h.page("covDownload('x.csv', 'a,b', 'text/csv')");
  const made = clone(h.page('__made'));
  report('covDownload hands the text to the browser as a Blob of the given type and returns true', ok === true && made.length === 1 && made[0].text === 'a,b' && made[0].type === 'text/csv');
  const before = clone(h.page('__made')).length;
  h.page("globalThis.URL = { createObjectURL: () => { throw new Error('no blob'); } };");
  const fail = h.page("covDownload('x.csv', 'a,b', 'text/csv')");
  const shown = h.page("covExportCsv('cells')");
  report('when the browser cannot make the file, covDownload returns false and the card says so, and that nothing was written',
    fail === false && shown === false && h.text('covOut').includes('مرورگر نتوانست فایل را بدهد؛ چیزی نوشته نشد.') && before === 1);
  h.off();
}

// ============================== the end ==============================
report(`no page run (${pages.length} of them) ended with an uncaught error or a rejected promise`, pages.every(h => h.errors.length === 0), pages.flatMap(h => h.errors).map(e => String(e && e.stack || e)).join(' | ').slice(0, 300));
done();
