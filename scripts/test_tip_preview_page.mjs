// Offline test of the tip preview on the page (production-cycle plan step 16): the card «نوک نازل روی جای فیدر (پیش‌نمایش)» in the
// feeders tab, and the placement tab's «نمایش نوک روی این قطعه (بدون حرکت)» under «تأیید موقعیت قطعه». Both ask GET
// /api/nozzle/tip-preview, which moves nothing and writes nothing. The page's one inline script runs unchanged in a node vm against a
// stand-in DOM (the same kind as scripts/test_run_page.mjs, trimmed to what these buttons need), a fake clock and a fake server that
// answers on localhost:8080 only. Nothing is contacted.
//
//   node scripts/test_tip_preview_page.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// What it proves, in order:
//   1  the two buttons are in the page once each, call their handlers, carry no data-motion mark, and sit where they should;
//   2  every code the server's preview can answer with has a Persian sentence in REFUSAL_CODE_FA (read from the server's own text);
//   3  the preview block asks one route, through serverFetch (so STOP aborts it), with no api(), no bare fetch, no pageMotion, no
//      timer, no storage, and no markup written from server data (its one innerHTML is the nozzle choices, built from a number);
//   4  opening the page asks nothing of the preview; the feeder button sends nozzle and id as typed (Persian digits as ASCII);
//   5  an answer is headed as a preview (پیش‌نمایش, بدون حرکت) and says the tip's place is predicted, not measured; with the offset not
//      measured it shows the warning sentence, the gantry target in Persian digits and the sentence that nothing moved, as a warning;
//      a measured answer inside the soft limits is shown plain (no tone class, never green) with the sentence that a preview is not
//      clearance to move; a pocket taught under another datum is shown as a warning with its sentence; a soft-limit answer shows the
//      warning and the server's own sentence, is shown as a warning, and is not a refusal;
//   6  a refusal is shown as its Persian sentence with the server's English text in brackets, and no code is shown raw: every code
//      the preview can answer with is tried;
//   7  a lost answer, an answer that is not understood, and a late answer to an older question are each shown as the page says;
//   8  the placement button sends the selected component's machine point (boardToMachine on the selected copy), with the nozzle the
//      component is assigned to, and sends nothing when there is no component, no board origin or no nozzle;
//   9  across the whole run no POST reaches the server from either button, and the nozzle choices follow the page's nozzle count.
//
// WARNING Nothing here is a safety function, and neither is the preview. A green run says the page asks what it should and shows what
// the server answered; it says nothing about the machine. The standing residuals are unchanged: a single-channel E-stop that needs a
// person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live
// only in the PowerShell host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief;
// the effect of 106r on a Z lift is unproven. Not verified here: a real browser, and anything on the machine.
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
const OFFSET_FA = 'جای نوک از فایل فاکتوری است؛ این نقطه هنوز اندازه‌گیری نشده';
const NO_MOTION_FA = 'هیچ حرکتی انجام نشد';

// ============================== 1. the page: the buttons as built ==============================
const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const server = readFileSync(serverPath, 'utf8').replace(/^﻿/, '');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

const tabFeeders = html.indexOf('<div class="view-panel" id="tab-feeders">');
const tabPlacement = html.indexOf('<div class="view-panel active" id="tab-placement">');
const tabCalib = html.indexOf('<div class="view-panel" id="tab-calib">');
const cardAt = html.indexOf('<div class="card" id="tpvCard">');
const placeAt = html.indexOf('id="tpvPlaceBtn"');
const fdhAt = html.indexOf('<div class="card" id="fdhCard">');
report('the feeder card is in the feeders tab, above the feeders-and-heights card', tabFeeders > 0 && cardAt > tabFeeders && cardAt < fdhAt && fdhAt < html.indexOf('<div class="view-panel" id="tab-runner">'));
report('the placement button is in the placement tab, in the position verification panel', tabPlacement > 0 && placeAt > tabPlacement && placeAt < tabCalib && placeAt > html.indexOf('id="verifyPanel"'));
const buttonTags = [...html.matchAll(/<button\b[^>]*\bid="(tpvFeederBtn|tpvPlaceBtn)"[^>]*>/g)].map(m => m[0]);
report('each button is in the page once, with its own id', buttonTags.length === 2 && uniq(buttonTags.map(t => /id="([^"]+)"/.exec(t)[1])).length === 2, String(buttonTags.length));
const feederBtn = buttonTags.find(t => t.includes('id="tpvFeederBtn"')) || '';
const placeBtn = buttonTags.find(t => t.includes('id="tpvPlaceBtn"')) || '';
report('the feeder button calls tpvPreviewFeeder() and the placement button calls tpvPreviewComponent()', feederBtn.includes('onclick="tpvPreviewFeeder()"') && placeBtn.includes('onclick="tpvPreviewComponent()"'));
report('neither button carries data-motion: a preview moves nothing, and the mark means the machine picks its own destination and goes', !/data-motion/.test(feederBtn) && !/data-motion/.test(placeBtn));
const feederBtnLabel = (html.slice(html.indexOf(feederBtn) + feederBtn.length).split('</button>')[0] || '').trim();
report('the feeder button reads «نمایش نوک روی جای فیدر (بدون حرکت)»', feederBtnLabel === 'نمایش نوک روی جای فیدر (بدون حرکت)', feederBtnLabel);
const placeBtnLabel = (html.slice(html.indexOf(placeBtn) + placeBtn.length).split('</button>')[0] || '').trim();
report('the placement button reads «نمایش نوک روی این قطعه (بدون حرکت)»', placeBtnLabel === 'نمایش نوک روی این قطعه (بدون حرکت)', placeBtnLabel);
const cardHtml = html.slice(cardAt, html.indexOf('</div>\n\n    <!-- ======================= FEEDERS AND HEIGHTS', cardAt));
report('the feeder card names the nozzle select, the feeder number box and says it is a preview that needs nozzle-calibration.json',
  /id="tpvNozzle"/.test(cardHtml) && /id="tpvFeeder"/.test(cardHtml) && /inputmode="numeric"/.test(cardHtml) && cardHtml.includes('فقط پیش‌نمایش') && cardHtml.includes('nozzle-calibration.json'));
report('the card and its output are the only things the preview adds to the markup, and no id of them is a name of the script',
  ['tpvCard', 'tpvNozzle', 'tpvFeeder', 'tpvFeederBtn', 'tpvOut', 'tpvPlaceBtn', 'tpvPlaceOut'].every(id => (html.match(new RegExp(`\\sid="${id}"`, 'g')) || []).length === 1)
  && !new RegExp('(^|\\n)(async\\s+)?(function|const|let|var)\\s+(tpvCard|tpvNozzle|tpvFeeder|tpvOut|tpvPlaceOut|tpvPlaceBtn|tpvFeederBtn)\\b').test(code));

// The server's codes: the route's own function and the calibration reader it calls.
const sLines = server.split('\n');
function fnText(name) {
  const i = sLines.findIndex(l => l.startsWith('function ' + name + ' ') || l.startsWith('function ' + name + '('));
  if (i < 0) return '';
  let j = i + 1;
  while (j < sLines.length && !sLines[j].startsWith('}')) j++;
  return sLines.slice(i, j + 1).join('\n');
}
const previewFn = fnText('Invoke-TipPreview');
const calibFn = fnText('Get-NozzleBoardXy');
report('the server has the preview function and the calibration place it calls', previewFn.length > 800 && calibFn.length > 300, `${previewFn.length} ${calibFn.length}`);
// H1 (2026-11-12): the refusal of a feeder that is not taught is made by one helper that every route shares (New-FeederNotTaughtRefusal), so the code literal is read from it,
// and the preview is checked to call it.
const notTaughtFn = fnText('New-FeederNotTaughtRefusal');
report('the preview refuses a feeder that is not taught through the shared helper, whose code is feeder_not_taught', /New-FeederNotTaughtRefusal \$fd \$rec/.test(previewFn) && /"feeder_not_taught"\)/.test(notTaughtFn), `${previewFn.length} ${notTaughtFn.length}`);
const codes = uniq([
  ...[...(previewFn + '\n' + calibFn + '\n' + notTaughtFn).matchAll(/"([a-z][a-z0-9_]*)"\s*\)+\s*(?:\}.*)?$/gm)].map(m => m[1]),
  ...[...(previewFn + '\n' + calibFn + '\n' + notTaughtFn).matchAll(/\bcode\s*=\s*"([a-z][a-z0-9_]*)"/g)].map(m => m[1]),
].filter(c => /^[a-z]+(_[a-z0-9]+)+$|^[a-z]+$/.test(c) && !['x', 'y'].includes(c)));
const MUST_CODES = ['preview_form', 'nozzle_id', 'feeder_id', 'feeders_file', 'feeder_not_taught', 'bad_target',
  'calibration_unreadable', 'calibration_missing', 'calibration_missing_copy', 'calibration_frame', 'top_link_missing', 'offset_missing'];
report('the scan of the server finds every code the preview can answer with (' + codes.join(', ') + ')', MUST_CODES.every(c => codes.includes(c)));
const fa0 = html.indexOf('const REFUSAL_CODE_FA = {');
const fa1 = html.indexOf('\n};', fa0);
const faTable = html.slice(fa0, fa1);
const faBlock = new Map([...faTable.matchAll(/^  ([a-z][a-z0-9_]*): '([^']*)'/gm)].map(m => [m[1], m[2]]));
const noFa = codes.filter(c => !faBlock.has(c));
report('every code the preview can answer with has a Persian sentence in REFUSAL_CODE_FA (without one: ' + noFa.join(', ') + ')', fa0 > 0 && noFa.length === 0);
report('the preview\'s own sentence, preview_form, says what the form needs and that nothing moved', (faBlock.get('preview_form') || '').includes('نه هر دو') && (faBlock.get('preview_form') || '').includes('هیچ حرکتی انجام نشد'));

// ============================== 2. the preview block: what it may reach ==============================
const tpvStart = code.indexOf('// === TPV BEGIN ===');
const tpvEnd = code.indexOf('// === TPV END ===');
const tpv = code.slice(tpvStart, tpvEnd);
report('the preview block is found, between its markers, outside the feeders-and-heights block', tpvStart > 0 && tpvEnd > tpvStart && tpvStart > code.indexOf('// === FDH END ==='));
const routesIn = uniq([...tpv.matchAll(/['"`](\/api\/[a-z\/-]+)/g)].map(m => m[1]));
report('the block asks exactly one route, /api/nozzle/tip-preview (found: ' + routesIn.join(', ') + ')', JSON.stringify(routesIn) === JSON.stringify(['/api/nozzle/tip-preview']));
report('... through serverFetch (so STOP aborts it), never a bare fetch, never api() (its answer would be a machine state), never pageMotion or a write route',
  !/\bfetch\(/.test(tpv.replace(/serverFetch\(/g, '')) && !/(^|[^A-Za-z])api\(/.test(tpv) && !/pageMotion|PAGE_MOTION|VCAL\.busy/.test(tpv) && !/\/api\/(feeder|head|cycle|nozzle\/go|jog|moveto|pump|run)/.test(tpv));
report('the block has no timer, no storage, no document.write and no eval (nothing that reads on its own or keeps state)',
  !/\bset(Interval|Timeout)\b|localStorage|sessionStorage|document\.write|insertAdjacentHTML|outerHTML|\beval\(|new Function/.test(tpv));
const innerWrites = [...tpv.matchAll(/\.innerHTML\s*=\s*([^;]*);/g)].map(m => m[1].trim());
report('the block writes markup only for the nozzle choices (one innerHTML, built from a number) and never from server data', innerWrites.length === 1 && innerWrites[0] === 'html' && /function tpvFillNozzle/.test(tpv));
report('the answer is written as text (textContent), never as markup', /el\.textContent = String\(text\);/.test(tpv) && !/tpvSay\([^)]*innerHTML/.test(tpv));
report('the setTab hook calls the nozzle choices when the feeders tab opens', /if \(name === 'feeders'\) \{ fdhShown\(\); tpvFillNozzle\(\); \}/.test(code));
report('the block has no data-motion mark or motion handler in its own markup, and its residuals are restated', !/data-motion/.test(cardHtml) && /E-Stop|E-stop/.test(tpv) && /EDM/.test(tpv) && /106r/.test(tpv));

// ============================== 3. the page in a vm, with a fake server ==============================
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
// The answer the server gives for a preview of nozzle 2 over feeder 3's pocket (300, 50), with nozzle 2's offset not measured.
const ANSWER_UNMEASURED = { ok: true, nozzle: 2, point_kind: 'feeder', feeder: 3, point: { x: 300, y: 50 }, gantry_target: { x: 288.5, y: 47 },
  tip_offset_mm: { x: 11.5, y: 3 }, tip_predicted: true, offset_measured: false, soft_limit_problem: '', motion: false, written: false,
  message: "Preview only: nothing moved and nothing was written. Nozzle 2's tip would be over feeder 3's pocket with the gantry at X 288.5, Y 47 mm. The tip's place is predicted from nozzle-calibration.json: nozzle 2's offset is not measured" };
const ANSWER_MEASURED = { ...ANSWER_UNMEASURED, offset_measured: true, message: 'Preview only: nothing moved and nothing was written. Nozzle 2 ...' };
// S1 (2026-11-11): the reference nozzle (nozzle 1 in the nozzle_1 frame, offset 0 by definition): offset_measured true (so a reader of that field alone keeps
// working) and offset_reference true; its message says it is the reference, never "not measured".
const ANSWER_REFERENCE = { ...ANSWER_MEASURED, nozzle: 1, offset_reference: true, gantry_target: { x: 290, y: 45 }, tip_offset_mm: { x: 10, y: 5 },
  message: "Preview only: nothing moved and nothing was written. Nozzle 1's tip would be over feeder 3's pocket with the gantry at X 290, Y 45 mm. The tip's place is predicted from nozzle-calibration.json: nozzle 1 is the reference nozzle, so its X/Y offset is 0 by definition and its place rests on top_link alone" };
const REFERENCE_FA = 'نازل ۱ نازل مرجع X/Y است: آفست X و Y آن به تعریف صفر است و اندازه‌گیری نمی‌شود؛ جای نوکش فقط به top_link (جای نازل ۱ روی دوربین بالا) بستگی دارد.';
const ANSWER_SOFT = { ...ANSWER_MEASURED, gantry_target: { x: 690, y: 47 }, soft_limit_problem: 'the gantry point X 690, Y 47 mm is outside the soft limits X 20..660, Y 20..500' };
// A pocket taught under another datum: the server still answers, and says so.
const ANSWER_STALE = { ...ANSWER_MEASURED, datum_current: false, feeder_datum_id: 'd0000000001', datum_id: 'd0000000002',
  message: "Preview only: nothing moved and nothing was written. Feeder 3's pocket was taught under datum d0000000001, and the current datum is d0000000002: the pocket's place in this frame may have moved, so this gantry target may be off by the datum shift" };
const PREVIEW_HEAD_FA = 'پیش‌نمایش (بدون حرکت)';
const PREDICTED_FA = 'جای نوک از روی فایل کالیبراسیون پیش‌بینی شده است، نه اندازه‌گیری روی دستگاه.';
const NOT_CLEARANCE_FA = 'این پیش‌نمایش آمادگی حرکت را تأیید نمی‌کند';
const DATUM_FA = 'این جیب با دیتوم دیگری یاد گرفته شده';
const pageRuns = [];
// Every press of a preview button is recorded with the POSTs that reached the server during that press alone.
// Boot-time POSTs from the page's own startup code are not counted against the previews.
const presses = [];
async function press(h, expr) {
  const from = h.requests.length;
  await h.page(expr);
  await h.settle();
  presses.push({ expr, posts: h.posts(from).map(r => r.method + ' ' + r.path) });
}
async function fresh() {
  const h = await bootPage();
  pageRuns.push(h);
  h.el('tpvNozzle').value = '2';
  h.el('tpvFeeder').value = '3';
  return h;
}

// 3a: the page boots, and opening it asks nothing of the preview
const h0 = await fresh();
report('the page runs its inline script in the vm with no uncaught error', h0.errors.length === 0, h0.errors.map(e => String(e && e.message)).join(' | '));
report('opening the page asks nothing of the preview (no GET of it before a button is pressed)', h0.gets(0).length === 0);
report('the nozzle choices follow the page\'s nozzle count (8 here): N1 to N8, and no N9', /value="8"/.test(h0.markup('tpvNozzle')) && !/value="9"/.test(h0.markup('tpvNozzle')), h0.markup('tpvNozzle').slice(0, 120));

// 4: the feeder button sends nozzle and id as typed
{
  const h = await fresh();
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_UNMEASURED }), once: true });
  h.el('tpvNozzle').value = '۲';
  h.el('tpvFeeder').value = '۳';
  const from = h.requests.length;
  await press(h, 'tpvPreviewFeeder()');
  await h.settle();
  const g = h.gets(from);
  report('the feeder button sends one GET of /api/nozzle/tip-preview, with nozzle=2 and id=3 (Persian digits written as ASCII)',
    g.length === 1 && g[0].method === 'GET' && g[0].query.nozzle === '2' && g[0].query.id === '3' && !('x' in g[0].query) && !('y' in g[0].query), JSON.stringify(g.map(r => [r.method, r.search])));
}

// 5: the answers, shown
{
  const h = await fresh();
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_UNMEASURED }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const t = h.text('tpvOut');
  report('an answer is headed as a preview, and says the tip\'s place is predicted, not measured', t.startsWith(PREVIEW_HEAD_FA) && t.includes(PREDICTED_FA), t);
  report('an answer with the offset not measured shows the warning sentence exactly', t.includes('⚠ ' + OFFSET_FA), t);
  report('... the gantry target in Persian digits (X ۲۸۸٫۵، Y ۴۷), and the sentence that nothing moved', t.includes('X ۲۸۸٫۵، Y ۴۷') && t.includes(NO_MOTION_FA), t);
  report('... the point (X ۳۰۰، Y ۵۰) and the nozzle, in Persian', t.includes('X ۳۰۰، Y ۵۰') && t.includes('نوک نازل ۲'), t);
  report('... shown as a warning (the class tpv-warn), and the server message in brackets', h.cls('tpvOut').includes('tpv-warn') && t.includes('(Preview only: nothing moved'), h.cls('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_MEASURED }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const m = h.text('tpvOut');
  report('a measured answer inside the soft limits shows no unmeasured warning, no datum warning, and the no-motion sentence', !m.includes(OFFSET_FA) && !m.includes('حدهای نرم') && !m.includes(DATUM_FA) && m.includes(NO_MOTION_FA), m);
  report('... is shown plain: no tone class at all (never green, and not a warning), since a preview is not clearance to move', !/tpv-(ok|warn|bad)/.test(h.cls('tpvOut')) && h.cls('tpvOut').includes('tpv-out'), h.cls('tpvOut'));
  report('... and says the tip\'s place is predicted, and that the preview is not clearance to move', m.includes(PREDICTED_FA) && m.includes(NOT_CLEARANCE_FA), m);
  report('a measured nozzle 2 says nothing of a reference (the reference sentence is only for an answer with offset_reference true)', !m.includes('نازل مرجع') && !t.includes('نازل مرجع'), m);
  // S1: the reference nozzle. Neither the unmeasured warning nor a warning tone: it is plain, as a measured answer is, and it says why.
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_REFERENCE }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const rf = h.text('tpvOut');
  report('S1: an answer for the reference nozzle shows its own sentence (offset 0 by definition, nothing to measure, the place rests on top_link alone)', rf.includes(REFERENCE_FA), rf);
  report('S1: ... and not the «not measured» warning, nor any warning mark', !rf.includes(OFFSET_FA) && !rf.includes('اندازه‌گیری نشده') && !rf.includes('⚠'), rf);
  report('S1: ... it still says the tip\'s place is predicted, not measured on the machine, that the preview is not clearance, that nothing moved, and shows the target (X ۲۹۰، Y ۴۵)', rf.includes(PREDICTED_FA) && rf.includes(NOT_CLEARANCE_FA) && rf.includes(NO_MOTION_FA) && rf.includes('X ۲۹۰، Y ۴۵') && rf.startsWith(PREVIEW_HEAD_FA), rf);
  report('S1: ... shown plain, as a measured answer is (no tone class: never green, not a warning)', !/tpv-(ok|warn|bad)/.test(h.cls('tpvOut')) && h.cls('tpvOut').includes('tpv-out'), h.cls('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ...ANSWER_REFERENCE, datum_current: false, feeder_datum_id: 'd1', datum_id: 'd2' } }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('S1: a reference answer for a pocket taught under another datum still warns about the datum (and only that), in the warning tone', h.text('tpvOut').includes(DATUM_FA) && h.text('tpvOut').includes(REFERENCE_FA) && !h.text('tpvOut').includes(OFFSET_FA) && h.cls('tpvOut').includes('tpv-warn'), h.text('tpvOut'));
  // The words follow offset_reference === true exactly; the tone follows offset_measured, as it always did.
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ...ANSWER_REFERENCE, offset_measured: false } }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('S1: an answer that says reference but not measured (the server never sends it) is still shown as a warning: the tone follows offset_measured', h.cls('tpvOut').includes('tpv-warn'), h.cls('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ...ANSWER_UNMEASURED, offset_reference: 'true' } }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('S1: offset_reference must be the boolean true: the text "true" is not the reference, the unmeasured warning stays', h.text('tpvOut').includes('⚠ ' + OFFSET_FA) && !h.text('tpvOut').includes('نازل مرجع'), h.text('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_UNMEASURED }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('S1: nozzle 2 not measured (offset_reference absent, as an older server sends it) keeps the warning and the warning tone', h.text('tpvOut').includes('⚠ ' + OFFSET_FA) && !h.text('tpvOut').includes('نازل مرجع') && h.cls('tpvOut').includes('tpv-warn'), h.text('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_STALE }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const st = h.text('tpvOut');
  report('a pocket taught under another datum is shown as a warning, with its sentence, and its answer still shown', st.includes(DATUM_FA) && st.includes('X ۲۸۸٫۵') && h.cls('tpvOut').includes('tpv-warn'), st);
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: ANSWER_SOFT }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const s = h.text('tpvOut');
  report('a soft-limit answer shows the warning and the server\'s own sentence in brackets, is shown as a warning, and is not a refusal',
    s.includes('هدف گانتری بیرون از حدهای نرم است') && s.includes('(the gantry point X 690') && s.includes(NO_MOTION_FA) && h.cls('tpvOut').includes('tpv-warn') && !s.includes('Cycle data refused') && !/tpv-bad/.test(h.cls('tpvOut')), s);
}

// 6: refusals: the Persian sentence, the English text in brackets, and no code shown raw, for every code the preview can answer with
{
  const h = await fresh();
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { error: 'Cycle data refused: feeder 3 has no taught position yet - teach it first', code: 'feeder_not_taught', motion: false } }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const t = h.text('tpvOut');
  report('a refusal shows its Persian sentence (feeder_not_taught) with the server\'s English text in brackets', t.includes(faBlock.get('feeder_not_taught')) && t.includes('(Cycle data refused: feeder 3'), t);
  report('... and the code itself is not on the page', !t.includes('feeder_not_taught') && h.cls('tpvOut').includes('tpv-bad'), t);
  const raw = [];
  for (const c of codes) {
    h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { error: 'the English text of ' + 'a refusal', code: c } }), once: true });
    await press(h, 'tpvPreviewFeeder()'); await h.settle();
    const out = h.text('tpvOut');
    if (!PERSIAN.test(out) || out.includes(c)) raw.push(c + (PERSIAN.test(out) ? '' : ' (no Persian)'));
  }
  report('every code the preview can answer with is shown as a Persian sentence and not as the code (' + codes.length + ' codes' + (raw.length ? '; raw or without Persian: ' + raw.join(', ') : '') + ')', raw.length === 0 && codes.length >= 11);
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { error: 'an unknown refusal', code: 'code_nobody_wrote' } }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  const u = h.text('tpvOut');
  report('a refusal with a code the page does not know shows the server\'s text, and no invented sentence', u.includes('an unknown refusal') && !PERSIAN.test(u.split('(')[0] || ''), u);
}

// 7: a lost answer, an answer that is not understood, and a late answer to an older question
{
  const h = await fresh();
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ throws: true }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('a lost answer says the answer did not arrive, that the preview moves nothing, and to ask again', h.text('tpvOut').includes('جواب سرور نرسید') && h.text('tpvOut').includes('هیچ حرکتی') && h.cls('tpvOut').includes('tpv-bad'), h.text('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ garbage: true, body: null }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('an answer that is not JSON says it was not understood, and claims nothing was calculated', h.text('tpvOut').includes('خوانده نشد') && h.cls('tpvOut').includes('tpv-bad'), h.text('tpvOut'));
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ok: true, nozzle: 2 } }), once: true });
  await press(h, 'tpvPreviewFeeder()'); await h.settle();
  report('an answer without a gantry target is not shown as a success: it says the answer was not read, with no success sentence, as bad', h.text('tpvOut').includes('خوانده نشد') && !h.text('tpvOut').includes(NO_MOTION_FA) && h.cls('tpvOut').includes('tpv-bad'), h.text('tpvOut'));
  // A late answer: the first question is held, the second is answered at once, then the first comes back.
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview' && r.query.id === '3', reply: () => ({ hold: true, body: ANSWER_UNMEASURED }), once: true });
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview' && r.query.id === '4', reply: () => ({ body: { error: 'Cycle data refused: feeder 4 has no taught position yet - teach it first', code: 'feeder_not_taught' } }), once: true });
  h.el('tpvFeeder').value = '3';
  const firstFrom = h.requests.length;
  const first = h.page('tpvPreviewFeeder()');
  await h.settle();
  h.el('tpvFeeder').value = '4';
  await press(h, 'tpvPreviewFeeder()');
  await h.settle();
  h.release();
  await first;
  await h.settle();
  presses.push({ expr: 'tpvPreviewFeeder() (held)', posts: h.posts(firstFrom).map(r => r.method + ' ' + r.path) });
  const late = h.text('tpvOut');
  report('a late answer to the first question is dropped: the second question\'s refusal stays on the page', late.includes(faBlock.get('feeder_not_taught')) && !late.includes(OFFSET_FA) && !late.includes('288'), late);
}

// 8: the placement button: the selected component's machine point, on the selected copy, with its nozzle
{
  const h = await fresh();
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ...ANSWER_MEASURED, nozzle: 2, gantry_target: { x: 100, y: 20 }, point: { x: 110, y: 70 } } }), once: true });
  h.page("components = [{ ref: 'R1', val: '10k', pkg: '0402', x: 10, y: 20, rot: 0, side: 'top', feeder: 3, nozzle: 2, skip: false }]; selectedIdx = 0; selectedCopy = 0; boardOrigin = { x: 100, y: 50 }; fidResult = null;");
  const from = h.requests.length;
  await press(h, 'tpvPreviewComponent()'); await h.settle();
  const g = h.gets(from);
  report('the placement button sends nozzle 2 and the machine point of R1 (board 10, 20 on origin 100, 50: X 110, Y 70)',
    g.length === 1 && g[0].query.nozzle === '2' && g[0].query.x === '110' && g[0].query.y === '70' && !('id' in g[0].query), JSON.stringify(g.map(r => r.search)));
  report('... and its answer is shown under the button, naming R1 and the nozzle, with the no-motion sentence', h.text('tpvPlaceOut').includes('R1') && h.text('tpvPlaceOut').includes('نوک نازل ۲') && h.text('tpvPlaceOut').includes(NO_MOTION_FA), h.text('tpvPlaceOut'));
  const k = h.requests.length;
  h.page("selectedCopy = 0; panel = { cols: 2, rows: 1, pitch_x: 80, pitch_y: 0, skip: [] }; selectedIdx = 0; components[0].nozzle = 2;");
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { ...ANSWER_MEASURED, nozzle: 2 } }), once: true });
  await press(h, 'selectedCopy = 1; tpvPreviewComponent()'); await h.settle();
  const g2 = h.gets(k);
  report('on the second copy of a two-board panel the point moves by the copy offset (X 190, Y 70): the page\'s own conversion is used',
    g2.length === 1 && g2[0].query.x === '190' && g2[0].query.y === '70', JSON.stringify(g2.map(r => r.search)));
  report('... and the placement answer names the copy', h.text('tpvPlaceOut').includes('برد ۲'), h.text('tpvPlaceOut'));
  // Refusals before any send
  const before = h.requests.length;
  h.page('selectedIdx = -1;');
  await press(h, 'tpvPreviewComponent()'); await h.settle();
  report('with no component selected it says so and sends nothing', h.text('tpvPlaceOut').includes('اول یک قطعه') && h.gets(before).length === 0);
  h.page("selectedIdx = 0; boardOrigin = null;");
  await press(h, 'tpvPreviewComponent()'); await h.settle();
  report('with no board origin it says so and sends nothing (the machine point is not known)', h.text('tpvPlaceOut').includes('مبدأ برد ثبت نشده') && h.gets(before).length === 0);
  h.page("boardOrigin = { x: 100, y: 50 }; components[0].nozzle = null;");
  await press(h, 'tpvPreviewComponent()'); await h.settle();
  report('with no nozzle assigned to the component it says so and sends nothing', h.text('tpvPlaceOut').includes('نازلی داده نشده') && h.gets(before).length === 0);
}

// 9: no press of either preview button sent a POST, and the nozzle choices follow the nozzle count
{
  const sent = presses.filter(p => p.posts.length > 0);
  report('no press of either preview button sent a POST (' + presses.length + ' presses across the page runs; the previews are reads)',
    presses.length >= 20 && sent.length === 0, sent.map(p => p.expr + ': ' + p.posts.join(', ')).join(' | ') || 'none');
  const h = pageRuns[0];
  h.page('NOZZLE_COUNT = 12;');
  h.page('tpvFillNozzle();');
  report('when the page knows 12 nozzles the choices are N1 to N12 (value 12 present, 13 absent)', /value="12"/.test(h.markup('tpvNozzle')) && !/value="13"/.test(h.markup('tpvNozzle')), h.markup('tpvNozzle').slice(-120));
}

for (const h of pageRuns) h.off();
done();
