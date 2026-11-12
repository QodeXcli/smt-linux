// Offline test of the fiducial correction going stale (H3, 2026-11-11: «a position he saved stays until he changes or recalibrates it»).
//
//   node scripts/test_fid_stale_page.mjs [path/to/index.html]
//
// The page reads the board's fiducial marks (fidResult: the correction, the time it was read, the datum it was read under) and every placement position, preview and run
// plan is worked out THROUGH it (fidFor, boardToMachine, machineToBoard). It is a measurement of the board that stood under the camera then. It stays until something that
// would make it untrue happens, and then it is cleared (clearFidResult) so that the next run reads the marks again: the board origin taught again, the axis flips changed,
// the panel changed (a REAL change: setting the same values again keeps it), a mark changed, the way of reading changed, and (added by H3) the conveyor taking the board in
// or out and a rail's width adjusted, which move the board that was read. No age threshold and no new refusal: only «read again».
//
// ONE test, run THREE times:
//   1. against the page as it is: after fidResult is set, each of the nine calls (teachBoardOrigin, onFlipChange, setPanel with a real change, setFidMark, setFidMode,
//      conveyorCmd('in'), conveyorCmd('out'), adjustRailWidth(+1), adjustRailWidth(-1)) leaves it null, and the calls that must NOT clear it (setPanel to the values it
//      already has, setFidMode to the mode it already has, a conveyor command with nothing to clear) leave it alone;
//   2. against a MUTATED copy of the page text for each of the seven functions, with that function's clearFidResult call removed: the test must FAIL, and fail on exactly that
//      function (a test that passes over a removed call guards nothing);
//   3. against a mutated copy with the clear moved ahead of setPanel's «nothing changed» check: the no-op case must fail.
// Then the card shows when the marks were read (in Persian digits, like the counts beside it), tolerates a stored time that is not a date, and the «confirm position» line says it
// was worked out with the correction WHEN THAT COPY has one (a correction read for another copy of the panel is not claimed for it). The conveyor and the rail say what was done
// (a command was SENT), never that the board moved: the server may have refused it.
//
// WARNING Nothing here is a safety function and none is added: clearing a correction moves nothing, sends nothing to a board and refuses nothing. A green run says the page
// forgets a correction when it can no longer be true; it does not say a correction that has NOT been cleared is true (the board can be moved by hand, and nothing detects that).
// The standing residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no external device
// monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2) undetected;
// the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser, PowerShell 5.1, the machine.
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
const BAD_WORDS = /undefined|NaN|\[object|Invalid/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const textOf = s => String(s).replace(/<[^>]*>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const escText = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;

// ============================== A. the text: every site that must clear the correction does ==============================
// The source of a top-level function, from its `function` line to the closing brace at the start of a line.
function fnSource(src, name) {
  const m = new RegExp(`^(?:async )?function ${name}\\(`, 'm').exec(src);
  if (!m) return null;
  const end = src.indexOf('\n}\n', m.index);
  return end < 0 ? null : src.slice(m.index, end + 3);
}
const SITES = ['teachBoardOrigin', 'onFlipChange', 'setPanel', 'setFidMark', 'setFidMode', 'conveyorCmd', 'adjustRailWidth'];
const bodies = Object.fromEntries(SITES.map(n => [n, fnSource(code, n)]));
report('A: the seven functions are each found once in the page', SITES.every(n => bodies[n] && code.indexOf(`function ${n}(`) === code.lastIndexOf(`function ${n}(`)), SITES.filter(n => !bodies[n]).join(', '));
report('A: each of the seven calls clearFidResult', SITES.every(n => bodies[n] && /\bclearFidResult\(/.test(bodies[n])), SITES.filter(n => !bodies[n] || !/\bclearFidResult\(/.test(bodies[n])).join(', '));
report('A: the conveyor and the rail width clear BEFORE they send (the board may have moved even if the answer is lost), and only when there is something to clear',
  /if \(fidResult\) clearFidResult\([^\n]*\);\n\s+await api\(`\/api\/conveyor/.test(bodies.conveyorCmd || '') && /if \(fidResult\) clearFidResult\([^\n]*\);\n\s+await api\(`\/api\/rail/.test(bodies.adjustRailWidth || ''));
report('A: this adds no age threshold (no arithmetic on fidResult.at against the clock) and no refusal to the conveyor or the rail width (no toast, no alert, no return before the request)',
  !/fidResult\.at\b[^\n]*(?:Date\.now|getTime|-\s*Date)/.test(code) && !/\b(?:showToast|alert)\(|\breturn\b/.test((bodies.conveyorCmd || '') + (bodies.adjustRailWidth || '')));

// ============================== B. the page, booted ==============================
async function bootPage(pageCode) {
  const clock = { now: 9_000_000, timers: new Map(), nextId: 1 };
  const requests = [];
  const errors = [];
  const confirms = [];
  const held = [];
  const holdPaths = new Set();
  const element = name => {
    const store = new Map();
    const kids = new Map();
    return new Proxy(function () {}, {
      get(t, p) {
        if (p === Symbol.toPrimitive) return () => '';
        if (p === Symbol.iterator) return function* () {};
        if (typeof p === 'symbol' || p === 'then') return undefined;
        if (p === 'innerHTML') return store.has('__markup') ? store.get('__markup') : '';
        if (p === 'textContent' || p === 'innerText') return store.has('__markup') ? textOf(store.get('__markup')) : '';
        if (store.has(p)) return store.get(p);
        if (p === 'value') return '';
        if (p === 'checked' || p === 'disabled' || p === 'hidden') return false;
        if (p === 'length') return 0;
        if (!kids.has(p)) kids.set(p, element(`${name}.${String(p)}`));
        return kids.get(p);
      },
      set(t, p, v) {
        if (p === 'innerHTML') store.set('__markup', v === null || v === undefined ? '' : String(v));
        else if (p === 'textContent' || p === 'innerText') store.set('__markup', escText(v === null || v === undefined ? '' : v));
        else store.set(p, v);
        return true;
      },
      apply() { return element(`${name}()`); },
    });
  };
  const byId = new Map();
  const document = element('document');
  document.hidden = false;
  document.getElementById = id => { if (!byId.has(id)) byId.set(id, element(`#${id}`)); return byId.get(id); };
  const state = {
    armed: true, gantry_enabled: true, datum_set: true, moving: false, x: 100, y: 80, datum_id: 'sh-0123456789', datum_source: 'switch_home',
    z_homed: true, z_unhomed: [], z_heights: {}, r_steps: {}, rotations: {}, limits: {}, nozzle_count: 8, z_cfg: { z_pulses_per_mm: 100, nozzle_count: 8 },
    motion_cfg: { level: 1 }, gantry_cfg: { cam_xx: 50, cam_xy: 0, cam_yx: 0, cam_yy: 50, bcam_xx: 20 }, last: '', valves: {}, lights: {}, server_started: 'boot-1',
  };
  const fetch = async (url, opts) => {
    url = String(url);
    opts = opts || {};
    const m = /^https?:\/\/([^/]+)(.*)$/.exec(url);
    const r = { method: (opts.method || 'GET').toUpperCase(), origin: m ? m[1] : 'localhost:8080', path: m ? m[2] : url, body: opts.body, at: clock.now };
    requests.push(r);
    if (r.origin !== 'localhost:8080') throw new TypeError('Failed to fetch');
    const answer = () => ({ ok: true, status: 200, headers: { get: () => null }, json: async () => clone(state), text: async () => JSON.stringify(state) });
    if ([...holdPaths].some(h => r.path.startsWith(h))) return new Promise(res => held.push(() => res(answer())));
    return answer();
  };
  const sandbox = {
    document, fetch,
    setTimeout: (fn, ms, ...a) => { const id = clock.nextId++; clock.timers.set(id, { due: clock.now + Math.max(0, +ms || 0), fn, a, every: 0 }); return id; },
    setInterval: (fn, ms, ...a) => { const id = clock.nextId++; const every = Math.max(1, +ms || 0); clock.timers.set(id, { due: clock.now + every, fn, a, every }); return id; },
    clearTimeout: id => clock.timers.delete(id), clearInterval: id => clock.timers.delete(id),
    performance: { now: () => clock.now },
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { reload() { errors.push(new Error('the page reloaded itself')); } },
    confirm: m => { confirms.push(String(m)); return true; }, alert: () => {}, prompt: () => null,
    addEventListener() {}, removeEventListener() {},
    console: { log() {}, info() {}, warn() {}, error() {} },
    AbortController, AbortSignal, DOMException, URLSearchParams, queueMicrotask,
  };
  sandbox.window = sandbox;
  const ctx = vm.createContext(sandbox);
  sandbox.__now = () => clock.now;
  vm.runInContext('Date.now = () => __now();', ctx);
  const settle = async () => { for (let i = 0; i < 8; i++) await new Promise(r => setImmediate(r)); };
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
  try { new vm.Script(pageCode, { filename: pagePath, lineOffset }).runInContext(ctx); } catch (e) { errors.push(e); }
  await settle();
  await advance(50);
  return {
    requests, errors, confirms, settle, advance, state, holdPaths,
    page: expr => vm.runInContext(expr, ctx),
    release: () => held.splice(0).forEach(f => f()),
    off: () => process.off('unhandledRejection', onRejection),
    text: id => String(document.getElementById(id).textContent),
    markup: id => String(document.getElementById(id).innerHTML),
  };
}

const FID = at => JSON.stringify({ mode: 'panel', at, datum_id: 'sh-0123456789', per: { '*': { nx: 10, ny: 20, px: 10.2, py: 20.1, cos: 1, sin: 0, theta_deg: 0, ln: null, lp: null, dist_err: null, shift: 0.22 } } });
const AT = '2026-11-11T08:15:30.000Z';

// The ONE test. Returns the list of calls that did NOT behave (empty = the page behaves), so that a mutated page can be asked the same thing.
async function battery(pageCode) {
  const bad = [];
  const h = await bootPage(pageCode);
  const setFid = () => h.page(`fidResult = ${FID(AT)}`);
  const isNull = () => h.page('fidResult === null');
  const check = async (label, call, expectNull) => {
    setFid();
    let threw = null;
    try { await h.page(call); } catch (e) { threw = e; }
    await h.settle();
    if (threw) bad.push(`${label} (threw: ${threw && threw.message})`);
    else if (isNull() !== expectNull) bad.push(label);
  };
  // the page holds what each call needs: a datum, a taught origin, a few parts, a panel
  h.page(`components = [{ ref: 'R1', val: '10k', pkg: '0603', x: 10, y: 20, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: true, skip: false }]; boardOrigin = { x: 100, y: 50, frame: { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '${AT}' } }; selectedIdx = 0; selectedCopy = 0`);
  h.page("document.getElementById('railMmInput').value = '5'");
  await check('teachBoardOrigin', 'teachBoardOrigin()', true);
  await check('onFlipChange', 'onFlipChange()', true);
  await check('setPanel, a real change', 'setPanel(2, 1, 12, 0)', true);
  await check('setPanel, the same values (nothing changed: it must keep the correction)', 'setPanel(panel.cols, panel.rows, panel.pitch_x, panel.pitch_y)', false);
  await check('setFidMark', "setFidMark(0, { x: 1, y: 2 }, 'test')", true);
  await check('setFidMark, clearing a mark', 'setFidMark(1, null)', true);
  h.page("fiducials.mode = 'panel'");
  await check('setFidMode, a real change', "setFidMode('each')", true);
  await check('setFidMode, the mode it already has (it must keep the correction)', "setFidMode('each')", false);
  h.page("fiducials.mode = 'panel'");
  await check("conveyorCmd('in')", "conveyorCmd('in')", true);
  await check("conveyorCmd('out')", "conveyorCmd('out')", true);
  await check('adjustRailWidth(+1)', 'adjustRailWidth(+1)', true);
  await check('adjustRailWidth(-1)', 'adjustRailWidth(-1)', true);
  // cleared FIRST: while the request is still unanswered the correction is already gone, and an answer that never comes does not bring it back
  for (const [label, call, path] of [["conveyorCmd('in') with the answer held", "conveyorCmd('in')", '/api/conveyor'], ['adjustRailWidth(+1) with the answer held', 'adjustRailWidth(+1)', '/api/rail']]) {
    h.holdPaths.add(path);
    setFid();
    const n0 = h.requests.length;
    const pending = h.page(call);
    await h.settle();
    const sent = h.requests.slice(n0).some(r => r.path.startsWith(path));
    if (!(sent && isNull())) bad.push(`${label} (the correction must be gone while the answer is pending)`);
    h.release(); h.holdPaths.delete(path);
    await pending; await h.settle();
  }
  // the log says what was DONE, not that the board moved: a refused command moved nothing, and the correction is cleared as a precaution only
  for (const [label, call, forbidden, required] of [["conveyorCmd('in')", "conveyorCmd('in')", 'بورد روی ریل جابه‌جا شد', 'فرمان جابه‌جایی بورد'], ['adjustRailWidth(+1)', 'adjustRailWidth(+1)', 'عرض ریل عوض شد', 'فرمان عوض کردن عرض ریل']]) {
    h.page("document.getElementById('jobLogBox').innerHTML = ''");
    setFid();
    await h.page(call);
    await h.settle();
    const logged = h.text('jobLogBox') + h.text('fidInfo');
    if (!(logged.includes('اصلاح مارک برد پاک شد') && logged.includes(required) && logged.includes('اگر سرور رد کند') && !logged.includes(forbidden))) bad.push(`${label} wording (it must say a command was SENT and that a refused one moved nothing, never that the board moved): ${logged.slice(0, 200)}`);
  }
  // with nothing to clear the command is sent as before and nothing is said about a correction
  h.page('fidResult = null');
  const logBefore = h.text('jobLogBox') + h.text('fidInfo');
  const n1 = h.requests.length;
  await h.page("conveyorCmd('in')");
  await h.settle();
  if (!h.requests.slice(n1).some(r => r.path === '/api/conveyor?dir=in')) bad.push("conveyorCmd('in') with nothing to clear: the command must still be sent");
  if ((h.text('jobLogBox') + h.text('fidInfo')) !== logBefore) bad.push("conveyorCmd('in') with nothing to clear: it must say nothing about a correction");
  if (h.errors.length) bad.push('page error: ' + h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
  return bad;
}

const real = await battery(code);
report('B: against the page as it is: all nine calls leave fidResult as they must (cleared; kept for a no-op), cleared before the request is answered, and nothing is said when there is nothing to clear', real.length === 0, real.join(' ; '));

// ============================== C. mutation: remove each call, the test must fail on that call ==============================
const NOOP = '\nfunction noopFid() {}\n';
const MUTANT_FAILS = {
  teachBoardOrigin: ['teachBoardOrigin'],
  onFlipChange: ['onFlipChange'],
  setPanel: ['setPanel, a real change'],
  setFidMark: ['setFidMark', 'setFidMark, clearing a mark'],
  setFidMode: ['setFidMode, a real change'],
  conveyorCmd: ["conveyorCmd('in')", "conveyorCmd('out')", "conveyorCmd('in') with the answer held"],
  adjustRailWidth: ['adjustRailWidth(+1)', 'adjustRailWidth(-1)', 'adjustRailWidth(+1) with the answer held'],
};
for (const name of SITES) {
  const src = bodies[name];
  const mutated = code.replace(src, src.replaceAll('clearFidResult(', 'noopFid(')) + NOOP;
  const differs = mutated !== code + NOOP;
  const bad = differs ? await battery(mutated) : ['(the mutation did not change the page)'];
  const want = MUTANT_FAILS[name];
  const names = bad.map(b => b.replace(/ \(.*$/, '').replace(/ \(the correction.*$/, ''));
  const hitsWanted = want.every(w => bad.some(b => b.startsWith(w)));
  const onlyThis = bad.every(b => want.some(w => b.startsWith(w)));
  report(`C: mutation, ${name} without its clearFidResult: the test FAILS, on exactly that function's calls (${want.join(', ')})`, differs && hitsWanted && onlyThis, bad.join(' ; ') || 'it passed');
}
{
  // the clear moved ahead of setPanel's «nothing changed» check: a no-op now wipes the correction
  const src = bodies.setPanel;
  const guard = "if (JSON.stringify(panel) === before) { renderPanelCard(); return; }";
  const ok = src.includes(guard);
  const mutated = ok ? code.replace(src, src.replace(guard, "clearFidResult('x', true); " + guard)) : code;
  const bad = ok ? await battery(mutated) : ['(the guard line was not found)'];
  report('C: mutation, setPanel clearing before its «nothing changed» check: the test FAILS on the no-op case (and only on it)', ok && bad.length === 1 && bad[0].startsWith('setPanel, the same values'), bad.join(' ; ') || 'it passed');
}

// ============================== D. the card shows when the marks were read, and tolerates a time that is not a date ==============================
{
  const h = await bootPage(code);
  h.page(`components = [{ ref: 'R1', val: '10k', pkg: '0603', x: 10, y: 20, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: false, skip: false }]; fiducials.marks = [{ x: 1, y: 2 }, { x: 3, y: 4 }]; fidResult = ${FID(AT)}; renderFidCard()`);
  const when = h.page(`faNum(faDateTime(Date.parse(${JSON.stringify(AT)})))`);
  const badge = h.text('fidBadge'), stats = textOf(h.markup('fidStats'));
  report('D: the badge says the marks were read and when (the page\'s own date and minutes, in Persian digits like the count beside it)', badge.includes('خوانده شد') && badge.includes(when) && when !== '—' && !/[0-9]/.test(when) && !/[0-9]/.test(badge), badge);
  report('D: the stats list «زمان خواندن» with the same time, in Persian digits', stats.includes('زمان خواندن') && stats.includes(when), stats);
  for (const [label, expr] of [['a stored time that is not a date', "'not a date'"], ['no stored time', 'undefined'], ['a number', '12345'], ['null', 'null']]) {
    h.page(`fidResult = ${FID(AT)}; fidResult.at = ${expr}; renderFidCard()`);
    const b = h.text('fidBadge'), s = textOf(h.markup('fidStats'));
    report(`D: ${label}: the card says «نامعلوم», not NaN, undefined or Invalid Date`, b.includes('نامعلوم') && s.includes('نامعلوم') && !BAD_WORDS.test(b) && !BAD_WORDS.test(s) && PERSIAN.test(b), `${b} | ${s}`);
  }
  report('D: no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

// ============================== E. «confirm position» says it was worked out with the correction ==============================
{
  const h = await bootPage(code);
  const setup = fid => h.page(`components = [{ ref: 'R1', val: '10k', pkg: '0603', x: 10, y: 20, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: false, skip: false }]; boardOrigin = { x: 100, y: 50, frame: { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '${AT}' } }; selectedIdx = 0; selectedCopy = 0; panel = { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] }; flip = typeof flip === 'undefined' ? undefined : flip; machineState.x = 110.1; machineState.y = 70.2; fidResult = ${fid}`);
  const logOf = () => h.text('jobLogBox');
  setup(FID(AT));
  h.page('confirmSelectedPosition()');
  await h.settle();
  const withFid = logOf();
  const when = h.page(`faNum(faDateTime(Date.parse(${JSON.stringify(AT)})))`);
  report('E: with a correction in force the «position confirmed» line says «با اصلاح مارک» and when the marks were read (Persian digits)', withFid.includes('تأیید شد') && withFid.includes('با اصلاح مارک') && withFid.includes(when) && !/[0-9]{4}\/[0-9]{2}/.test(withFid), withFid.slice(0, 300));
  setup('null');
  h.page('components[0].verified = false; confirmSelectedPosition()');
  await h.settle();
  const without = logOf();
  const firstLine = without.split('\n')[0];
  report('E: with no correction the line does NOT claim one', firstLine.includes('تأیید شد') && !firstLine.includes('با اصلاح مارک'), firstLine.slice(0, 300));
  // a correction read for ANOTHER copy of the panel is not claimed for this one: in «each» mode a correction exists per copy (fidFor(k) = per['*'] || per[k]), and a position confirmed on copy 1
  // when only copy 0 was read was NOT worked out through any correction. (A «fidResult exists» test would claim it.)
  const FID_PER0 = JSON.stringify({ mode: 'each', at: AT, datum_id: 'sh-0123456789', per: { 0: { nx: 10, ny: 20, px: 10.2, py: 20.1, cos: 1, sin: 0, theta_deg: 0, ln: null, lp: null, dist_err: null, shift: 0.22 } } });
  const eachSetup = copy => h.page(`components = [{ ref: 'R1', val: '10k', pkg: '0603', x: 10, y: 20, rot: 0, side: 'top', feeder: 1, nozzle: 1, verified: false, skip: false }]; boardOrigin = { x: 100, y: 50, frame: { datum_id: 'sh-0123456789', datum_source: 'switch_home', taught_at: '${AT}' } }; selectedIdx = 0; selectedCopy = ${copy}; panel = { cols: 2, rows: 1, pitch_x: 50, pitch_y: 0, skip: [] }; machineState.x = 110.1; machineState.y = 70.2; fidResult = ${FID_PER0}; document.getElementById('jobLogBox').innerHTML = ''`);
  eachSetup(1);
  const claimed1 = h.page('fidFor(1) === null');
  h.page('confirmSelectedPosition()');
  await h.settle();
  const line1 = logOf().split('\n')[0];
  report('E: a correction read for copy 0 only is NOT claimed for a position confirmed on copy 1', claimed1 && line1.includes('تأیید شد') && !line1.includes('با اصلاح مارک'), line1.slice(0, 300));
  eachSetup(0);
  h.page('confirmSelectedPosition()');
  await h.settle();
  const line0 = logOf().split('\n')[0];
  report('E: ...and IS claimed for a position confirmed on copy 0, the copy that was read', h.page('fidFor(0) !== null') && line0.includes('تأیید شد') && line0.includes('با اصلاح مارک'), line0.slice(0, 300));
  report('E: no page error', h.errors.length === 0, h.errors.map(e => (e && e.message) || String(e)).join(' | '));
  h.off();
}

done();
