// Offline test of the page's side of the Z belief and the Z timing measurement (production-cycle plan step 13):
// the Z card (webui/index.html: zTimingCard, zBeliefBox, zTimingOut, zTimingMeasure), renderZBelief, renderZTiming, and
// the Persian for the step-13 refusals, both by code (REFUSAL_CODE_FA) and by text alone (REFUSAL_FA). Moves nothing
// and opens no socket: the page's requests are answered by the fake fetch below.
//
//   node scripts/test_page_z_timing.mjs [path/to/index.html] [path/to/webui-server.ps1]
//
// The belief shown is the server's word, and it is what this server COMMANDED: the head board reports no height. The page
// shows the label the server sends ('Z: timed belief (assumed)') as text, and escapes every server string it writes as HTML.
//
// WARNING Nothing here is a safety function, and neither is the page. A green run says the page shows what the server
// said; it says nothing about the machine. The standing residuals are unchanged: a single-channel E-stop that needs a
// person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; racking
// (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z height is a belief; and the effect of 106r on a
// Z lift is unproven.
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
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

// The step-13 codes the server answers with, and the text each one begins with (the server's own, for the text-only path).
const STEP13 = {
  z_down_gantry_moving: 'Gantry moving - Z down waits for it to stop. Nothing was sent.',
  z_down_no_gantry_state: "ZMC not connected - Z down waits until the gantry's state can be read. Nothing was sent.",
  z_down_feeder_stroke: 'Feeder stroke still running - Z down waits until it has finished. Nothing was sent.',
  nozzle_down_board: 'Nozzle down: 3 (33 mm) - the feeders, the conveyor, the clamp and the rail wait until every nozzle is raised. Nothing was sent.',
  z_timing_nozzle: 'Z timing refused: nozzle 13 is not fitted. Nothing was sent.',
  z_timing_not_homed: 'Z timing refused: nozzle 2 has no known height, because it has not been homed. Reset first. Nothing was sent.',
  z_timing_depth: "Z timing refused: the depth must be above 0 and no deeper than 42 mm. Nothing was sent.",
  z_timing_not_heard: "Z timing refused: this PC does not hear the boards' reports on UDP 6666, so the head board's answers would not be seen. Nothing was sent.",
  z_timing_gantry_busy: 'Z timing refused: the gantry is moving, or its state cannot be read. Nothing was sent.',
  z_timing_not_sent: 'Z timing stopped: the Z frame did not leave this PC, so nothing was timed. Nothing more was sent.',
};
// The server's codes, from its own text: each code is a quoted constant in the server, and the page must answer for it.
const server = readFileSync(serverPath, 'utf8').replace(/^﻿/, '');
const missingInServer = Object.keys(STEP13).filter(c => !server.includes('"' + c + '"'));
report('the server carries every step-13 refusal code', missingInServer.length === 0, missingInServer.join(', '));

// ---------------------------------- the page's script ----------------------------------
const html = readFileSync(pagePath, 'utf8');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 5).join(' | '));
if (syntax.status !== 0) done();

// Enough of a DOM for the page to boot: every element accepts any property and any call, keeps
// what is written to it, and reads as empty.
function element(name, preset) {
  const store = new Map(Object.entries(preset || {}));
  const kids = new Map();
  return new Proxy(function () {}, {
    get(t, p) {
      if (p === Symbol.toPrimitive) return () => '';
      if (p === Symbol.iterator) return function* () {};
      if (typeof p === 'symbol' || p === 'then') return undefined;
      if (store.has(p)) return store.get(p);
      if (p === 'value' || p === 'textContent' || p === 'innerHTML' || p === 'innerText') return '';
      if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
      if (p === 'length') return 0;
      if (!kids.has(p)) kids.set(p, element(`${name}.${String(p)}`));
      return kids.get(p);
    },
    set(t, p, v) { store.set(p, v); return true; },
    apply() { return element(`${name}()`); },
  });
}
const byId = new Map();
const el = id => { if (!byId.has(id)) byId.set(id, element(`#${id}`)); return byId.get(id); };
// The nozzle select is registered before the page boots, so the options the page appends to it are recorded.
const nozzleOptions = [];
byId.set('zTimingNozzle', element('#zTimingNozzle', { options: nozzleOptions, appendChild: o => { nozzleOptions.push(o); return o; } }));
const document = element('document', { hidden: false, visibilityState: 'visible', getElementById: el });

// Every request the page makes, answered at once with what `answers` holds for its path.
const requests = [];
const answers = new Map();
const statusBase = { armed: false, gantry_enabled: false, datum_set: true, server_started: 'boot-1', last: '' };
function fakeFetch(url, opts) {
  const path = String(url).replace(/^https?:\/\/[^/]+/, '');
  const method = ((opts && opts.method) || 'GET').toUpperCase();
  requests.push({ method, path });
  const body = answers.has(path) ? answers.get(path) : statusBase;
  if (String(url).startsWith('http://localhost:8082')) return Promise.reject(new TypeError('Failed to fetch'));
  return Promise.resolve({ ok: true, status: 200, json: async () => JSON.parse(JSON.stringify(body)), text: async () => JSON.stringify(body) });
}
const noop = () => 0;
const sandbox = {
  document, fetch: fakeFetch,
  setTimeout: noop, setInterval: noop, clearTimeout: noop, clearInterval: noop,
  performance: { now: () => 0 },
  localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
  location: { reload() {} },
  confirm: () => true, alert: () => {}, prompt: () => null,
  addEventListener() {}, removeEventListener() {},
  console: { log() {}, info() {}, warn() {}, error() {} },
  AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
};
sandbox.window = sandbox;
const ctx = vm.createContext(sandbox);
const page = expr => vm.runInContext(expr, ctx);
const pageErrors = [];
process.on('unhandledRejection', e => { pageErrors.push(e); });
try {
  new vm.Script(code, { filename: pagePath, lineOffset }).runInContext(ctx);
} catch (e) { pageErrors.push(e); }
async function settle() { for (let i = 0; i < 6; i++) await new Promise(r => setImmediate(r)); }
await settle();
report('the page boots in the vm', pageErrors.length === 0, pageErrors.map(e => (e && e.message) || String(e)).join(' | '));

// ------------------------------- every step-13 code has its Persian -------------------------------
const PERSIAN = /[؀-ۿ]/;
const table = name => page(`(typeof ${name} === 'object' && ${name}) ? JSON.parse(JSON.stringify(${name})) : null`);
const refusalFa = table('REFUSAL_CODE_FA') || {};
const missing = keys => keys.filter(k => typeof refusalFa[k] !== 'string' || !PERSIAN.test(refusalFa[k]));
report('every step-13 refusal code has a Persian sentence in REFUSAL_CODE_FA', missing(Object.keys(STEP13)).length === 0, missing(Object.keys(STEP13)).join(', '));
report('the step-13 Persian sentences say nothing was sent, where that is the case',
  ['z_down_gantry_moving', 'z_down_no_gantry_state', 'z_down_feeder_stroke', 'nozzle_down_board', 'z_timing_nozzle', 'z_timing_not_homed', 'z_timing_depth', 'z_timing_not_heard', 'z_timing_gantry_busy']
    .every(k => /هیچ فرمانی فرستاده نشد/.test(refusalFa[k] || '')));
report('z_timing_not_sent says the frame did not leave and that the nozzle may be down',
  /فرستاده نشد/.test(refusalFa.z_timing_not_sent || '') && /پایین مانده/.test(refusalFa.z_timing_not_sent || ''));
// A Z UP is not locked by the gantry rule, and the sentence says so. It does not say "always allowed": a STOP refuses a raise too.
report('z_down_gantry_moving says a raise is not locked by this rule (it does not say always allowed)', /بالا بردن نازل با این قاعده قفل نمی‌شود/.test(refusalFa.z_down_gantry_moving || '') && !/همیشه مجاز/.test(refusalFa.z_down_gantry_moving || ''));
report('z_down_feeder_stroke says the feeder stroke is still running and that nothing was sent',
  /حرکت فیدر هنوز در جریان است/.test(refusalFa.z_down_feeder_stroke || '') && /هیچ فرمانی فرستاده نشد/.test(refusalFa.z_down_feeder_stroke || ''));

// The same refusals from their text alone (an answer without its code), each to its own Persian.
const byText = (msg) => page(`translateRefusal(${JSON.stringify(msg)})`);
report('Move-NozzleZ\'s gantry text (no code) gets the Z-down sentence', byText(STEP13.z_down_gantry_moving).startsWith(refusalFa.z_down_gantry_moving));
report('the feeder, conveyor, clamp and rail text (no code) gets the nozzle-down sentence', byText(STEP13.nozzle_down_board).startsWith(refusalFa.nozzle_down_board));
report('the measurement\'s not-heard text (no code) gets its own sentence', byText(STEP13.z_timing_not_heard).startsWith(refusalFa.z_timing_not_heard));
report('the measurement\'s not-sent text (no code) gets its own sentence', byText(STEP13.z_timing_not_sent).startsWith(refusalFa.z_timing_not_sent));
report('the feeder-stroke text (no code) gets its own sentence', byText(STEP13.z_down_feeder_stroke).startsWith(refusalFa.z_down_feeder_stroke));
// A nozzle the server holds because its raise was not sent: the English names it, in brackets, under the nozzle-down sentence.
const heldMsg = 'Nozzle down: 3 (raise not sent, last height 33 mm) - the feeders, the conveyor, the clamp and the rail wait until every nozzle is raised. Nothing was sent.';
report('a held nozzle (raise not sent) is refused under the nozzle-down sentence, with the server\'s text in brackets', byText(heldMsg).startsWith(refusalFa.nozzle_down_board) && byText(heldMsg).includes('(raise not sent, last height 33 mm)'), byText(heldMsg));
const half = 'Z timing stopped half-way: the nozzle was left at 5 mm, not raised. Head board command not delivered: x. Nothing was sent.';
report('a half-way stop of the measurement says the nozzle was left down, in Persian', /نیمه‌کاره ماند/.test(byText(half)) && /پایین مانده/.test(byText(half)));
report('a refused measurement with no text rule of its own still says it did not finish', /انجام نشد/.test(byText('Z timing refused: something new. Nothing was sent.')));
const byCode = page(`translateRefusal(${JSON.stringify(STEP13.z_timing_depth)}, 'z_timing_depth')`);
report('translateRefusal reads the code first: the Persian, then the English in brackets',
  byCode.startsWith(refusalFa.z_timing_depth) && byCode.endsWith('(' + STEP13.z_timing_depth + ')'), byCode);

// ------------------------------------ the card ------------------------------------
const zCard = el('zTimingCard');
report('the Z card is in the page, with its nozzle select, depth input and the measurement button',
  /id="zTimingCard"/.test(html) && /id="zTimingNozzle"/.test(html) && /id="zTimingMm"/.test(html)
  && /<button data-motion class="btn btn-primary" onclick="zTimingMeasure\(\)">اندازه‌گیری زمان Z<\/button>/.test(html));
report('the page\'s measurement button is a motion (data-motion), as the Z moves are', /data-motion[^>]*onclick="zTimingMeasure\(\)"/.test(html));
report('the card says Z stays open loop and that the heights are commanded, in Persian',
  /حلقهٔ باز است/.test(html) && /فقط همان چیزی است که این سرور فرمان داده/.test(html));

// The belief: the server's label as text, the rows, and the escaping of a hostile nozzle label.
const HOSTILE = '<img src=x onerror="alert(1)">&\'';
const belief = {
  label: 'timed belief (assumed)', text: 'Z: timed belief (assumed)', source: 'commanded', timing_source: 'assumed', homed: true,
  gantry_travel_since_clear_mm: 1.5,
  nozzles: [
    { nozzle: 1, cmd_steps: 3300, busy_ms_left: 1200, believed_down: true, source: 'commanded' },
    { nozzle: 2, cmd_steps: 0, busy_ms_left: 0, believed_down: false, source: 'commanded' },
    { nozzle: HOSTILE, cmd_steps: 500, busy_ms_left: 0, believed_down: false, source: 'commanded' },
    // A raise whose frame did not leave: held at its earlier height, believed down until a later move or a zero supersedes it.
    { nozzle: 4, cmd_steps: 0, busy_ms_left: 0, believed_down: true, held: true, frame_left: false, source: 'commanded' },
  ],
};
page(`updateUI(${JSON.stringify(Object.assign({}, statusBase, { z_belief: belief }))})`);
const boxHtml = String(el('zBeliefBox').innerHTML);
// The label is Persian, built from the server's timing source; the server's English label is the title (one hover away).
report('the belief label is Persian (باور Z بر پایهٔ فرمان، مدل زمان فرضی), and the server\'s English label is its title',
  String(el('zBeliefLabel').textContent) === 'باور Z بر پایهٔ فرمان (مدل زمان: فرضی، هنوز اندازه‌گیری نشده)' && String(el('zBeliefLabel').title) === 'Z: timed belief (assumed)',
  String(el('zBeliefLabel').textContent) + ' | ' + String(el('zBeliefLabel').title));
report('the belief rows show each nozzle\'s commanded height in mm (33.0 mm for 3300 pulses at 100 per mm)', boxHtml.includes('33.0') && boxHtml.includes('5.0'), boxHtml.slice(0, 300));
report('a believed-down nozzle is shown as believed down, and the busy time left in ms', boxHtml.includes('1200') && boxHtml.includes('بله'));
report('a held nozzle (its raise not sent) says why it is down, in Persian', boxHtml.includes('بله، چون بالا بردن فرستاده نشد'), boxHtml.slice(0, 200));
report('the model is said to be assumed, in Persian', /مدل زمان فرضی است/.test(boxHtml));
report('the gantry travel since a nozzle went down is shown in mm against the allowance', /1\.5/.test(boxHtml) && /حد مجاز/.test(boxHtml));
report('a hostile nozzle label is escaped, never markup', !boxHtml.includes('<img') && boxHtml.includes('&lt;img src=x onerror=&quot;alert(1)&quot;&gt;'), boxHtml.slice(0, 200));
const optionValues = nozzleOptions.map(o => o.value).join(',');
report('the nozzle select of the measurement is filled once, with nozzles 1 to 8 (the page\'s NOZZLE_COUNT)', optionValues === '1,2,3,4,5,6,7,8', optionValues);

// A status without a belief (an older server) leaves the card as it was, and throws nothing.
page(`updateUI(${JSON.stringify(statusBase)})`);
report('a status without z_belief throws nothing and leaves the belief box as it was', String(el('zBeliefBox').innerHTML) === boxHtml && pageErrors.length === 0);
report('a later status does not fill the nozzle select a second time', nozzleOptions.length === 8, String(nozzleOptions.length));

// ------------------------------------ the measurement ------------------------------------
// The button's request: the nozzle and the depth the card holds, sent as a POST to the measurement route.
el('zTimingNozzle').value = '2';
el('zTimingMm').value = '5';
answers.set('/api/head/z-timing?nozzle=2&mm=5', Object.assign({}, statusBase, {
  z_timing_last: {
    nozzle: 2, mm: 5, home_pulses: 0, depth_pulses: 500, window_ms: 3000,
    timing: { base_ms: 300, ms_per_mm: 100, source: 'assumed' },
    // The shape the server sends (Invoke-ZTimingStroke): each stroke carries its window_ms and sign_checked (always false).
    summary: 'Z timing, nozzle 2 to 5 mm: down stroke: first report after 250 ms (z,500,s: its size is the commanded 500 pulses); up stroke: no head report in 3 s. The sign of the head board\'s report is not checked: its convention is unverified. The timing model (assumed) is unchanged.',
    down: { sent: true, left: true, first_after_ms: 250, first_pulses: 500, commanded_pulses: 500, matches: true, predicted_ms: 800, window_ms: 3000, sign_checked: false },
    up: { sent: true, left: true, first_after_ms: null, first_pulses: null, commanded_pulses: 0, matches: false, predicted_ms: 800, window_ms: 3000, sign_checked: false },
  },
}));
await page("zTimingMeasure()");
await settle();
const req = requests.find(r => r.path === '/api/head/z-timing?nozzle=2&mm=5');
report('the measurement button sends the nozzle and the depth to /api/head/z-timing, as a POST', !!req && req.method === 'POST', JSON.stringify(requests.slice(-3)));
const outHtml = String(el('zTimingOut').innerHTML);
report('the timeline shows the down stroke\'s size as equal to the command, in Persian, and the nozzle and depth', outHtml.includes('برابر با فرمان است') && outHtml.includes('(فرمان <span class="num">500</span> پالس)') && outHtml.includes('اندازه‌گیری نازل <span class="num">2</span>'), outHtml.slice(0, 400));
report('the server\'s summary is kept in the paragraph\'s title, escaped (its apostrophe as &#39;, one hover away)', outHtml.includes('title="Z timing, nozzle 2 to 5 mm:') && outHtml.includes('board&#39;s'), outHtml.slice(0, 300));
report('a stroke with no report in its window says so, in Persian, with the window in seconds (span form)', /گزارشی در <span class="num">3<\/span> ثانیه نرسید/.test(outHtml));
report('the timeline says in Persian that the timing model is unchanged, and the server\'s sentence is in the title', /مدل زمان هنوز فرضی است و تغییری نکرد/.test(outHtml) && /title="[^"]*is unchanged/.test(outHtml));
report('the sign of the head board\'s report is said not to be checked, in Persian', /علامت گزارش‌های برد هد بررسی نمی‌شود/.test(outHtml));

answers.set('/api/head/z-timing?nozzle=13&mm=5', Object.assign({}, statusBase, { error: STEP13.z_timing_nozzle, code: 'z_timing_nozzle' }));
el('zTimingNozzle').value = '13';
el('zTimingMm').value = '5';
await page('zTimingMeasure()');
await settle();
const toastZ = String(el('refusalToast').textContent || '');
report('a refused measurement shows its code\'s Persian in the toast, with the English in brackets',
  toastZ.includes(refusalFa.z_timing_nozzle) && toastZ.includes('(' + STEP13.z_timing_nozzle + ')'), toastZ);

// A STOP served during the measurement answers with the state, which has no z_timing_last: the card keeps what it had.
page(`updateUI(${JSON.stringify(statusBase)})`);
report('a state without z_timing_last throws nothing and leaves the timeline as it was', String(el('zTimingOut').innerHTML) === outHtml && pageErrors.length === 0);

// ------------------------------------ the text-only refusals in the toast ------------------------------------
answers.set('/api/head/z?nozzle=2&mm=5', Object.assign({}, statusBase, { error: STEP13.z_down_gantry_moving, code: 'z_down_gantry_moving' }));
await page("api('/api/head/z?nozzle=2&mm=5')");
await settle();
const toastDown = String(el('refusalToast').textContent || '');
report('a Z-down refused while the gantry moves shows its Persian in the toast', toastDown.includes(refusalFa.z_down_gantry_moving), toastDown);

done();
