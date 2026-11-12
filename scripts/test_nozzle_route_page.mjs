// Offline test of the nozzle route test (S4, 2026-11-11): the card under «تأیید موقعیت قطعه» that brings nozzle n's TIP over a part of the board, ONE PART PER CLICK, so that
// the operator can look at whether the tip is on the part. The move is the placement tab's own route (tipGoPartRun in the TIPGO block: the server's tip preview, the soft
// limits, the questions, ONE POST /api/nozzle/go-tip, the wait for the controller's counter); the card adds a list, a pointer to the next row, the page's own prediction beside
// the server's target and the controller's reading, and the operator's «با چشم» answer, which lives in the page's memory only. The page's one inline script runs unchanged in a
// node vm against a stand-in DOM, a fake clock and a fake server that answers on localhost:8080 only (its tip preview does the server's arithmetic in exact decimals, and its
// go-tip answer puts the gantry's counter on the target). Nothing is contacted and nothing moves.
//
//   node scripts/test_nozzle_route_page.mjs [path/to/index.html]
//
// What it proves:
//   TEXT  the NRT block calls nothing but a pinned set of functions, none of which sends a request but the two it reaches through (tpvAsk, a GET; tipGoPartRun, the guarded move);
//         it has no loop, no timer, no request of its own, no confirm, no storage, no Z, valve or vacuum call; the only place in the whole page that names /api/nozzle/go-tip is
//         tipGoPartRun and the only callers of tipGoPartRun are the placement tab's button and nrtGoRun; nrtGo is the pageMotion wrapper and is named in PAGE_MOTION_FA; only the two
//         go buttons carry data-motion; the block never assigns to the job, the origin, the panel, the marks, a feeder or the calibration.
//   PAGE  the list is the parts that will be placed, with a nozzle, on one board (all of them, one per nozzle, or one nozzle's); ONE click is exactly one preview GET and one go-tip
//         POST for exactly that part's point and nozzle, and nothing follows however long the clock runs; «next» picks the first row not tried yet and is still one part; a target
//         outside the limits, an unmeasured offset, a stale datum, a refused or lost answer, a click during a move or beside a 0201 plan send what the existing route sends (nothing, or
//         a question first); the card shows the PAGE's prediction beside the SERVER's target and the controller's counter and says when the two differ; the operator's answer is memory only;
//         a changed origin, nozzle or job makes a result old; the part selected in the table, the verified flag, the job's snapshot and the calibration are untouched; and across the whole
//         run the only request that could move anything was POST /api/nozzle/go-tip, once per click that got past the route's checks.
//
// WARNING Nothing here is a safety function. A green run says the page sends what the existing guarded route sends, one part per click, and shows predictions as predictions; it says
// nothing about where a tip really is. The standing residuals are unchanged: a single-channel E-stop that needs a person, and it is the only stop known to reach all three controllers; no
// external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit (the soft limits live only in the PowerShell host); racking (Y1 against Y2)
// undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift is unproven. Not verified here: a real browser, PowerShell 5.1, and anything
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
const PERSIAN = /[؀-ۿ]/;
const BAD_WORDS = /undefined|NaN|\[object|null/;
const clone = o => (o === undefined ? undefined : JSON.parse(JSON.stringify(o)));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const uniq = a => [...new Set(a)].sort();
const stripLine = t => t.split('\n').map(l => l.replace(/(^|[^:'"`\\])\/\/.*$/, '$1')).join('\n');
const count = (t, s) => t.split(s).length - 1;

const html = readFileSync(pagePath, 'utf8').replace(/^﻿/, '');
const scripts = [...html.matchAll(/<script(\s[^>]*)?>([\s\S]*?)<\/script>/g)].filter(m => !/\ssrc\s*=/.test(m[1] || ''));
if (scripts.length !== 1) { report(`the page has exactly one inline script (found ${scripts.length})`, false); done(); }
const code = scripts[0][2];
const lineOffset = html.slice(0, scripts[0].index + scripts[0][0].indexOf('>') + 1).split('\n').length - 1;
const syntax = (await import('node:child_process')).spawnSync(process.execPath, ['--check', '-'], { input: code, encoding: 'utf8' });
report('node --check on the whole inline script', syntax.status === 0, (syntax.stderr || '').trim().split('\n').slice(0, 3).join(' | '));
if (syntax.status !== 0) done();

// ============================== the text: what the block can reach ==============================
const n0 = code.indexOf('// === NRT BEGIN ===');
const n1 = code.indexOf('// === NRT END ===');
const blk = code.slice(n0, n1);
const blkCode = stripLine(blk);
report('the NRT block is found between its markers, after the REACH block (whose marks it reuses) and the TIPGO block (whose route it uses)',
  n0 > code.indexOf('// === REACH END ===') && n0 > code.indexOf('// === TIPGO END ===') && n1 > n0 && code.indexOf('// === NRT BEGIN ===', n0 + 1) < 0);
// the function bodies of the block
function bodyOf(name) {
  const at = blk.search(new RegExp(`(^|\\n)(async )?function ${name}\\(`));
  if (at < 0) return null;
  const open = blk.indexOf('{', blk.indexOf(')', at));
  let d = 0, i = open;
  for (; i < blk.length; i++) { const c = blk[i]; if (c === '{') d++; else if (c === '}') { d--; if (d === 0) break; } }
  return stripLine(blk.slice(open, i + 1));
}
const FUNCS = ['nrtSay', 'nrtCopyNow', 'nrtEligible', 'nrtList', 'nrtMoved', 'nrtResolve', 'nrtSetScope', 'nrtSetCopy', 'nrtClear', 'nrtEye', 'nrtPreview', 'nrtGo', 'nrtGoRun', 'nrtNext', 'nrtOneLine', 'nrtResultHtml', 'nrtRender'];
const bodies = Object.fromEntries(FUNCS.map(f => [f, bodyOf(f)]));
report('every function of the block is found (' + FUNCS.length + ')', FUNCS.every(f => bodies[f] !== null), FUNCS.filter(f => bodies[f] === null).join(','));

// the calls the block makes: names only, not after a dot, with strings taken out
const callNames = t => {
  const noStr = t.replace(/'(?:[^'\\\n]|\\.)*'/g, "''").replace(/"(?:[^"\\\n]|\\.)*"/g, '""');
  const out = new Set();
  for (const m of noStr.matchAll(/(?<![\w$.])([A-Za-z_$][\w$]*)\s*\(/g)) out.add(m[1]);
  return [...out].filter(n => !['if', 'for', 'while', 'switch', 'catch', 'function', 'return', 'typeof', 'async', 'await'].includes(n)).sort();
};
const OWN = ['eyeOf', ...FUNCS, 'nrtKey', 'nrtTried'];
const external = callNames(blkCode).filter(n => !OWN.includes(n) && !['Map', 'WeakMap', 'Number', 'Set', 'String', 'isFinite'].includes(n));
const EXPECTED_EXTERNAL = ['boardToMachine', 'copyCount', 'esc', 'faNum', 'pageMotion', 'placedCopies', 'reachBoardBadge', 'reachBoardGeometry', 'reachFaNum', 'reachFrameNote', 'tipGoPartRun', 'tipGoPartTarget', 'tpvAsk', 'tpvFa', 'tpvSay'];
report('the block calls exactly these functions of the page and no others: ' + EXPECTED_EXTERNAL.join(', '), same(external, EXPECTED_EXTERNAL), external.join(','));
report('... of them only two can send anything: tpvAsk (one read-only GET of the tip preview) and tipGoPartRun (the placement tab\'s guarded move, TIPGO block); the rest draw, convert or read',
  !external.some(n => /^(serverFetch|fetch|api|jobCall|jog|moveTo|move|send|post|logAction|showToast|confirm)/i.test(n)));
report('the block makes no request of its own: no fetch, no serverFetch, no api(), no route, no POST, no XMLHttpRequest, no beacon, no WebSocket, no confirm/alert/prompt',
  !/(^|[^A-Za-z_.])(fetch|serverFetch|api|jobCall|XMLHttpRequest|sendBeacon|WebSocket|confirm|alert|prompt)\s*\(/.test(blkCode) && !/\/api\//.test(blkCode) && !/method\s*:/.test(blkCode) && !/go-tip|go-feeder/.test(blkCode));
report('it has no timer and no loop that could carry a move on by itself: no setTimeout, setInterval, requestAnimationFrame, no while, no do, and in the functions that act (nrtGo, nrtGoRun, nrtNext, nrtPreview, nrtEye, nrtResolve) not even a for, forEach, map or reduce',
  !/\b(setTimeout|setInterval|requestAnimationFrame|queueMicrotask)\b/.test(blkCode) && !/\bwhile\s*\(|\bdo\s*\{/.test(blkCode)
  && ['nrtGo', 'nrtGoRun', 'nrtNext', 'nrtPreview', 'nrtEye', 'nrtResolve'].every(f => !/\bfor\s*\(|\.forEach\(|\.map\(|\.reduce\(|\.filter\(/.test(bodies[f])));
report('it moves nothing but through the one route: no Z, nozzle lift, valve, vacuum, pump, jog, park or head call and no eval, no storage, no write',
  !/jogNozZ|nozToTop|jogMm|jog\(|moveCameraTo|moveTo|zMove|headZ|valve|vacuum|pump|purge|rotate|park|\beval\(|new Function|localStorage|sessionStorage|writeFile|indexedDB|document\.cookie/i.test(blkCode));
report('tipGoPartRun is called once in the block, from nrtGoRun, as the only thing that moves; nrtGoRun is called only by the wrapper nrtGo',
  count(blkCode, 'tipGoPartRun(') === 1 && /tipGoPartRun\(/.test(bodies.nrtGoRun) && count(blkCode, 'nrtGoRun(') === 2 && /pageMotion\('nrtGo', \(\) => nrtGoRun\(i\)\)/.test(bodies.nrtGo));
report('the wrapper has the page\'s shape (async function NAME(args) { return pageMotion(\'NAME\', () => NAMERun(args)); }) and PAGE_MOTION_FA names it in Persian',
  /^async function nrtGo\(i\) \{ return pageMotion\('nrtGo', \(\) => nrtGoRun\(i\)\); \}$/m.test(blk) && (() => { const pa = /const PAGE_MOTION_FA = \{([\s\S]*?)\n\};/.exec(code); return !!pa && /nrtGo: '[^']*[؀-ۿ][^']*'/.test(pa[1]); })());
report('nrtGo is named in the block only by its wrapper, by nrtNext (once, after picking the row) and by the onclick of the row buttons; nrtPreview calls tpvAsk once and nothing that moves',
  count(blkCode, 'nrtGo(') === 3 && count(bodies.nrtNext, 'nrtGo(') === 1 && count(blkCode, 'onclick="nrtGo(${i})"') === 1 && count(bodies.nrtPreview, 'tpvAsk(') === 1 && count(blkCode, 'tpvAsk(') === 1 && !/tipGoPartRun|nrtGo/.test(bodies.nrtPreview));
// who can reach the move in the whole page
const pageCode = stripLine(code);
const goTipAt = [...pageCode.matchAll(/\/api\/nozzle\/go-tip/g)].length;
report('/api/nozzle/go-tip is named once in the whole page\'s code, inside tipGoPartRun; /api/nozzle/go-feeder once, inside tipGoFeederRun',
  goTipAt === 1 && /async function tipGoPartRun\([^)]*\) \{[\s\S]*?\/api\/nozzle\/go-tip[\s\S]*?\n\}/.test(pageCode) && [...pageCode.matchAll(/\/api\/nozzle\/go-feeder/g)].length === 1 && /async function tipGoFeederRun\(\) \{[\s\S]*?\/api\/nozzle\/go-feeder[\s\S]*?\n\}/.test(pageCode));
const callersOf = name => [...pageCode.matchAll(new RegExp(`(?<![\\w$.])(?<!function )${name}\\(`, 'g'))].map(m => {
  const before = pageCode.slice(0, m.index);
  const f = [...before.matchAll(/(?:^|\n)(?:async )?function ([A-Za-z0-9_$]+)\(/g)].pop();
  return f ? f[1] : '?';
});
report('the only callers of tipGoPartRun are the placement tab\'s button (tipGoComponentRun) and nrtGoRun ; the only callers of tipGoRun are tipGoFeederRun and tipGoPartRun',
  same(uniq(callersOf('tipGoPartRun')), ['nrtGoRun', 'tipGoComponentRun']) && same(uniq(callersOf('tipGoRun')), ['tipGoFeederRun', 'tipGoPartRun']), JSON.stringify([uniq(callersOf('tipGoPartRun')), uniq(callersOf('tipGoRun'))]));
report('the move is asked after the checks that need no server (the origin, the nozzle, the question about the origin\'s frame, the point), in the same order as the placement button: tipGoPartTarget(c, k, out, true) first',
  /async function tipGoPartRun\(c, k, out\) \{\s*const t = tipGoPartTarget\(c, k, out, true\);\s*if \(!t\) return false;\s*return tipGoRun\(/.test(pageCode)
  && /if \(!boardOrigin\)[\s\S]*?Number\.isInteger\(n\)[\s\S]*?forMove && !jobUseGate\('move'[\s\S]*?boardToMachine\(c, k\)[\s\S]*?isFinite\(m\.x\)/.test(/function tipGoPartTarget[\s\S]*?\n\}/.exec(pageCode)[0]));
// what the block writes
const assigns = [...blkCode.matchAll(/(?<![\w$.])([A-Za-z_$][\w$]*)((?:\.[\w$]+)*)\s*=(?![=>])/g)].map(m => m[1] + m[2]);
const writesPage = assigns.filter(a => /^(components|boardOrigin|panel|fidResult|fiducials|JOB|REACH|calibData|machineState|selectedIdx|selectedCopy|TIPGO|FDH|jobName|currentSideFilter)(\.|$)/.test(a));
report('the block writes none of the page\'s job or machine state: not the components, the origin, the panel, the marks, the selection, the job bar, a feeder, the calibration or the move\'s own flags (it writes NRT and its own locals)',
  writesPage.length === 0, writesPage.join(','));
report('its one innerHTML is the card body (nrtBody); NRT.steps and the answers are Maps in memory: no storage, no file, no request carries them',
  count(blkCode, 'innerHTML') === 1 && /body\.innerHTML = h/.test(blkCode) && /steps: new Map\(\)/.test(blkCode));
report('the block restates the residuals (the E-stop single-channel and needs a person and is the only stop to reach all three controllers, EDM, guard interlock, drive-enforced limit, racking, vendor boards, 106r) and says it is not a safety function and that nothing says the tip arrived',
  (() => { const f = blk.replace(/\n\/\/ ?/g, ' '); return /not a safety function/i.test(f) && /E-stop is single-channel\s+and needs a person/.test(f) && /only stop known to reach all three controllers/.test(f) && /external device monitoring \(EDM\)/.test(f) && /no guard interlock/.test(f)
    && /racking \(Y1 against Y2\) undetected/.test(f) && /vendor boards acknowledge nothing/.test(f) && /106r/.test(f) && /nothing says the tip ARRIVED/.test(f); })());
report('the block says what each thing is: PREDICTED (the gantry\'s place and that the tip is then over the part), READ (the counter), LOOKED AT (the operator\'s opinion, memory only) and that nothing here is TAUGHT or MEASURED',
  /PREDICTED/.test(blk) && /READ:/.test(blk) && /LOOKED AT/.test(blk) && /memory only/.test(blk) && /Nothing here is\s*\/*\s*TAUGHT or MEASURED/.test(blk.replace(/\n\/\/ ?/g, ' ')));

// the card and its buttons
const cardAt = html.indexOf('id="nrtCard"');
const cardEnd = html.indexOf('<!-- 2. MICRON CALIBRATION 0201 STUDIO TAB -->');
const cardHtml = html.slice(html.lastIndexOf('<div', cardAt), cardEnd);
report('the card «تست مسیر نازل روی برد» is in the page once, on the placement tab, after the table of parts and on a row of its own (it spans both columns of the tab\'s grid: its table is six columns wide and was reached by a sideways scroll in the half-width column)',
  count(html, 'id="nrtCard"') === 1 && count(html, 'id="nrtBody"') === 1 && count(html, 'id="nrtOut"') === 1 && cardAt > html.indexOf('id="verifyPanel"') && cardAt > html.indexOf('<!-- Placement List Table -->') && cardAt < cardEnd
  && cardHtml.includes('<h2>تست مسیر نازل روی برد</h2>') && /id="nrtCard"[^>]*grid-column:\s*1\s*\/\s*-1/.test(html.slice(cardAt - 5, cardAt + 200)));
const cardPlain = cardHtml.replace(/<!--[\s\S]*?-->/g, '');
report('the card itself has no button (the buttons are drawn with the list), says one part per click, no Z, no valve or vacuum, nothing recorded as measured, and that the placement tab\'s route with all its checks is what moves',
  !/<button\b/.test(cardPlain) && cardPlain.includes('هر دکمه یک قطعه و یک حرکت گانتری است') && cardPlain.includes('هیچ نازلی پایین نمی‌آید') && cardPlain.includes('چیزی ذخیره یا به‌عنوان اندازه‌گیری ثبت نمی‌شود')
  && cardPlain.includes('«بردن نوک نازل روی این قطعه» است با همهٔ بررسی‌هایش'));
report('... its warning names the move, the nozzles up and a hand on the E-stop, says the tip\'s place is a prediction and the E-stop is single-channel, needs a person and is the only stop to all three controllers, and the residuals (EDM, guard, software-only soft limits, racking)',
  cardPlain.includes('گانتری را حرکت می‌دهد: نازل‌ها باید بالا باشند و دست روی E-Stop') && cardPlain.includes('پیش‌بینی است') && cardPlain.includes('E-Stop یک‌کاناله است و باید کسی دست روی آن باشد') && cardPlain.includes('تنها توقفی است که به هر سه کنترلر می‌رسد')
  && cardPlain.includes('پایش وسیله‌ی بیرونی (EDM) و قفل در محافظ نداریم') && cardPlain.includes('هیچ کنترلر یا درایوی حد حرکت را اجرا نمی‌کند (حدهای نرم فقط در نرم‌افزار چک می‌شوند)') && cardPlain.includes('کج شدن Y1/Y2 را چیزی تشخیص نمی‌دهد')
  && cardPlain.includes('بردهای فروشنده هیچ فرمانی را تأیید نمی‌کنند') && cardPlain.includes('اثر فرمان توقف بر Z ثابت نشده است')
  && !cardPlain.includes('لنگیدن') && !cardPlain.includes('دستگاه EDM'));   // the page's own words for these (the neighbouring cards), not «لنگی» (runout) or «an EDM device»
const gen = blkCode;
const genButtons = [...gen.matchAll(/<button([^>]*)>/g)].map(m => m[1]);
const motionButtons = genButtons.filter(a => /\bdata-motion\b/.test(a)).map(a => /onclick="(\w+)\(/.exec(a)[1]);
const plainButtons = genButtons.filter(a => !/\bdata-motion\b/.test(a)).map(a => /onclick="(\w+)\(/.exec(a)[1]);
report('of the buttons the block draws exactly the two that lead to a move carry data-motion (nrtNext and nrtGo); «نمایش نوک (بدون حرکت)», the three eye answers and «پاک‌کردن» do not',
  same(motionButtons.sort(), ['nrtGo', 'nrtNext']) && same(uniq(plainButtons), ['nrtClear', 'nrtEye', 'nrtPreview']), JSON.stringify([motionButtons, plainButtons]));
report('every handler in the markup it draws is one of its own functions (nrtNext, nrtClear, nrtPreview, nrtGo, nrtEye, nrtSetScope, nrtSetCopy)',
  same(uniq([...gen.matchAll(/onclick="(\w+)\(|onchange="(\w+)\(/g)].map(m => m[1] || m[2])), ['nrtClear', 'nrtEye', 'nrtGo', 'nrtNext', 'nrtPreview', 'nrtSetCopy', 'nrtSetScope']));
report('the table redraws the card (renderPlacementTable calls nrtRender in both its ends), so the list follows the job; nothing else calls nrtRender but the card\'s own functions',
  count(pageCode, 'nrtRender()') >= 10 && /function renderPlacementTable\(\) \{[\s\S]*?nrtRender\(\);\s*return;[\s\S]*?nrtRender\(\);[^\n]*\n\}/.test(pageCode));
report('the block\'s names are not element ids (the page keeps globals and ids apart): NRT, NRT_*, nrt* functions against the ids nrtCard, nrtBody, nrtOut, nrtBadge, nrtScope, nrtCopy, nrtStyles',
  !['nrtCard', 'nrtBody', 'nrtOut', 'nrtBadge', 'nrtScope', 'nrtCopy', 'nrtStyles'].some(id => new RegExp(`(^|\\n)(async )?(function|const|let|var) ${id}\\b`).test(pageCode)));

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
  const toasts = [];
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
  return {
    requests, errors, rules, clock, settle, advance, document, confirms, answer, status, toasts,
    page: expr => vm.runInContext(expr, ctx),
    release: () => held.splice(0).forEach(f => f()),
    off: () => process.off('unhandledRejection', onRejection),
    el: id => document.getElementById(id),
    markup: id => String(document.getElementById(id).innerHTML),
    text: id => String(document.getElementById(id).textContent),
    cls: id => String(document.getElementById(id).className || ''),
  };
}

// ---- the data the fake server holds: the factory's nozzle pitch in X, a Y offset on nozzle 5, the top camera 10 and 20 mm from nozzle 1, soft limits 20..660 and 20..500
const OFF_X = [0, 22.25, 44.2, 66.1, 86.7, 109.6, 133.2, 154.8];
const OFF_Y = [0, 0, 0, 0, 0.35, 0, 0, 0];
const TOP = { x: 10, y: 20 };
const LIM = { x_min: 20, x_max: 660, y_min: 20, y_max: 500 };
const MEASURED = n => n <= 2;   // nozzle 1 is the reference, 2 was measured; 3..8 are the factory's seed
const calOf = () => ({
  offset_frame: 'nozzle_1', top_link: { x_mm: TOP.x, y_mm: TOP.y, source: 'imprint, top camera' },
  nozzles: Object.fromEntries(OFF_X.map((x, i) => [String(i + 1), { id: i + 1, letter: 'ABCDEFGH'[i], offset_x_mm: x, offset_y_mm: OFF_Y[i], calibrated: MEASURED(i + 1), offset_source: MEASURED(i + 1) ? 'bottom camera' : 'factory seed' }])),
});
const feedersView = () => ({ file: 'cycle.json', cycle: {}, board: {}, nozzle_count: 8, feeders: { feeder_count: 80, feeders: Object.fromEntries(Array.from({ length: 80 }, (_, i) => [String(i + 1), { x_mm: 300, y_mm: 200, datum_id: 'D1' }])) } });
// the server's arithmetic in exact decimals (integers of a millionth of a millimetre), half to EVEN, with nothing of the page in it
const U = v => { const s = Number(v).toFixed(6); const neg = s[0] === '-'; const d = BigInt(s.replace('-', '').replace('.', '')); return neg ? -d : d; };
const r3 = u => { const a = u < 0n ? -u : u; let q = a / 1000n; const r = a % 1000n; if (r > 500n || (r === 500n && q % 2n === 1n)) q += 1n; return u < 0n ? -q : q; };
const L3 = v => BigInt(Math.round(v * 1000));
function serverTarget(n, x, y) {
  const gx = Number(r3(U(x) - U(TOP.x) - U(OFF_X[n - 1]))) / 1000, gy = Number(r3(U(y) - U(TOP.y) - U(OFF_Y[n - 1]))) / 1000;
  const out = gx < LIM.x_min || gx > LIM.x_max || gy < LIM.y_min || gy > LIM.y_max;
  return { gx, gy, out };
}
const PREVIEW_BASE = { ok: true, point_kind: 'point', tip_predicted: true, motion: false, written: false, message: 'Preview only: nothing moved.' };
const GO_OK = { success: true, message: 'The tip is moving over the point', feeders: { feeders: {} }, cycle: {} };
process.setMaxListeners(100);
const posts = (h, from = 0) => h.requests.slice(from).filter(r => r.method === 'POST' && r.origin === 'localhost:8080' && r.path !== '/api/status' && r.path !== '/api/production/stats');
const goReqs = (h, from = 0) => h.requests.slice(from).filter(r => r.path === '/api/nozzle/go-tip');
const prevReqs = (h, from = 0) => h.requests.slice(from).filter(r => r.path === '/api/nozzle/tip-preview');
async function fresh() {
  const h = await bootPage();
  allPages.push(h);
  h.bootEnd = h.requests.length;
  h.stat = { x: 100.5, y: 50.25, moving: false };
  h.cal = calOf();
  h.datumCurrent = true;
  h.skew = { x: 0, y: 0 };      // the fake server's target is this far from the true arithmetic (to show the page notices)
  h.hold = false;
  h.counterOff = { x: 0, y: 0 };   // the controller's counter stands this far from the target when the gantry has arrived (the page accepts 0.01 mm)
  h.previewFor = r => {
    const n = Number(r.query.nozzle), x = Number(r.query.x), y = Number(r.query.y);
    const t = serverTarget(n, x, y);
    const gt = { x: t.gx + h.skew.x, y: t.gy + h.skew.y };
    return {
      ...PREVIEW_BASE, nozzle: n, point: { x, y }, gantry_target: gt, tip_offset_mm: { x: OFF_X[n - 1], y: OFF_Y[n - 1] },
      offset_measured: MEASURED(n), offset_reference: n === 1, datum_current: h.datumCurrent, frame_verdict: h.datumCurrent ? 'same' : 'other',
      soft_limit_problem: t.out ? `the gantry target X ${gt.x}, Y ${gt.y} is outside the soft limits` : '',
    };
  };
  h.rules.push({ match: r => r.path === '/api/status' && r.method === 'POST', reply: () => ({ body: { ...baseStatus(), ...h.stat } }) });
  h.rules.push({ match: r => r.path === '/api/calibration/get', reply: () => ({ body: clone(h.cal) }) });
  h.rules.push({ match: r => r.path === '/api/cycle/data', reply: () => ({ body: feedersView() }) });
  h.rules.push({ match: r => r.path === '/api/nozzle/tip-preview', reply: r => ({ body: h.previewFor(r) }) });
  h.rules.push({ match: r => r.path === '/api/nozzle/go-tip' && r.method === 'POST', reply: r => {
    const t = serverTarget(Number(r.query.nozzle), Number(r.query.x), Number(r.query.y));
    h.stat = { x: t.gx + h.skew.x + h.counterOff.x, y: t.gy + h.skew.y + h.counterOff.y, moving: false };   // the gantry arrives; the status says so
    return h.hold ? { body: clone(GO_OK), hold: true } : { body: clone(GO_OK) };
  } });
  await h.page('reachEnsure(true)');
  return h;
}
// Runs expr (a promise) to its end while the fake clock runs (the wait polls the status every 150 ms).
async function drive(h, expr, maxMs = 45000) {
  let finished = false, result;
  const p = Promise.resolve(h.page(expr)).then(v => { finished = true; result = v; });
  for (let t = 0; !finished && t < maxMs; t += 100) await h.advance(100);
  await p;
  return result;
}
const OX = 200, OY = 100;   // the board origin: far enough from the low X limit for nozzle 8 (it must stand 154.8 mm further left than nozzle 1)
const P = (ref, x, y, nozzle, extra) => Object.assign({ ref, val: '', pkg: 'R0603', x, y, rot: 0, side: 'top', skip: false, feeder: 20, nozzle, verified: false }, extra || {});
const PANEL1 = { cols: 1, rows: 1, pitch_x: 0, pitch_y: 0, skip: [] };
function setJob(h, spec) {
  h.page(`components = ${JSON.stringify(spec.components)}; boardOrigin = ${JSON.stringify(spec.origin === undefined ? { x: OX, y: OY } : spec.origin)}; panel = ${JSON.stringify(spec.panel || PANEL1)}; fidResult = ${JSON.stringify(spec.fid || null)}; selectedIdx = ${spec.sel === undefined ? -1 : spec.sel}; selectedCopy = 0; NRT.steps.clear();`);
  h.el('flipX').checked = !!spec.flipX;
  h.el('flipY').checked = !!spec.flipY;
  h.page('renderPlacementTable()');
}
// The job most tests use: twelve parts that will be placed, on nozzles 1..8 (R1..R8) and 2, 2, 5, 8 again (R9..R12), and three that will not (left out, bottom layer, no nozzle).
const JOB = () => [
  P('R1', 10, 10, 1), P('R2', 20, 10, 2), P('R3', 30, 10, 3), P('R4', 40, 10, 4), P('R5', 50, 10, 5), P('R6', 60, 10, 6), P('R7', 70, 10, 7), P('R8', 80, 10, 8),
  P('R9', 15, 30, 2), P('R10', 25, 30, 2), P('R11', 35, 30, 5), P('R12', 45, 30, 8),
  P('X1', 5, 5, 3, { skip: true }), P('X2', 6, 6, 3, { side: 'bottom' }), P('X3', 7, 7, null),
];
const rows = h => h.page('NRT.shown.map(e => e.ref)');
const body = h => h.markup('nrtBody');
const rowHtml = (h, ref) => (body(h).split('</tr>').find(r => r.includes(`<b>${ref}</b>`)) || '');
const rowText = (h, ref) => textOf(rowHtml(h, ref));
const out = h => h.text('nrtOut');
// «نرفت: <reason>» is a row that was tried and did not go; «هنوز نرفته» (not yet gone) CONTAINS «نرفت», so a bare includes() cannot tell the two apart
const notGone = t => t.includes('نرفت (هیچ فرمانی فرستاده نشد):') && !t.includes('هنوز نرفته') && !t.includes('نتیجه نامعلوم');
// a move whose command LEFT the page and whose arrival was not seen: not «نرفت» (nothing was sent) and not «رفت»: its effect is unknown
const sentUnsure = t => t.includes('فرمان فرستاده شد؛ نتیجه نامعلوم') && t.includes('ایستادن گانتری روی هدف دیده نشد') && !t.includes('نرفت') && !t.includes('رفت؛');
const shownTexts = [];
const note = (tag, t) => { if (typeof t === 'string' && t !== '') shownTexts.push([tag, t]); };

// ============================== 1. the list ==============================
{
  const h = await fresh();
  report('the page boots without an error; the card draws nothing risky before a job exists: «هنوز قطعه‌ای وارد نشده است»', h.errors.length === 0 && textOf(body(h)).includes('') && (h.page('renderPlacementTable()'), h.text('nrtBody').includes('هنوز قطعه‌ای وارد نشده است')), h.errors.map(e => String(e && e.message)).join(' | '));
  setJob(h, { components: JOB() });
  report('scope «همهٔ قطعه‌های نصب‌شدنی»: the twelve parts that will be placed with a nozzle, in the table\'s order; the part left out, the one on the bottom layer and the one with no nozzle are not in it',
    same(rows(h), ['R1', 'R2', 'R3', 'R4', 'R5', 'R6', 'R7', 'R8', 'R9', 'R10', 'R11', 'R12']), JSON.stringify(rows(h)));
  report('... and the card says how many are in the list, how many were not tried, and that one part has no nozzle (left out and bottom parts are not counted as missing one)',
    textOf(body(h)).includes('۱۲ قطعه در فهرست') && textOf(body(h)).includes('۱۲ هنوز امتحان نشده') && textOf(body(h)).includes('۱ قطعهٔ نصب‌شدنی نازل ندارد و در فهرست نیست'), textOf(body(h)).slice(0, 400));
  h.page("nrtSetScope('one_per_nozzle')");
  report('scope «یک قطعه برای هر نازلِ استفاده‌شده»: the first part of each assigned nozzle, nozzle by nozzle (R1..R8)', same(rows(h), ['R1', 'R2', 'R3', 'R4', 'R5', 'R6', 'R7', 'R8']), JSON.stringify(rows(h)));
  h.page("nrtSetScope('nozzle:2')");
  report('scope «فقط قطعه‌های نازل ۲»: its three parts, R2, R9, R10', same(rows(h), ['R2', 'R9', 'R10']), JSON.stringify(rows(h)));
  report('... the scope select offers all, one per nozzle and one entry per nozzle that has parts (8), and shows the chosen one', (() => { const m = body(h); return (m.match(/<option value=/g) || []).length === 10 && m.includes('<option value="nozzle:2" selected>') && m.includes('فقط قطعه‌های نازل ۸'); })());
  h.page("nrtSetScope('banana'); nrtSetScope('nozzle:x');");
  report('a scope that is not one of those is ignored (the list stays that of nozzle 2)', same(rows(h), ['R2', 'R9', 'R10']));
  h.page("nrtSetScope('nozzle:9')");
  report('a scope with no part (nozzle 9) is an empty list that says so, and there is no row to press', rows(h).length === 0 && textOf(body(h)).includes('در این فهرست قطعه‌ای نیست') && !body(h).includes('onclick="nrtGo('));
  h.page("nrtSetScope('all')");
  // a panel: the copy select appears only for a panel; boards left out are not offered
  report('with a single board there is no choice of board', !body(h).includes('id="nrtCopy"'));
  setJob(h, { components: JOB(), panel: { cols: 2, rows: 2, pitch_x: 300, pitch_y: 200, skip: [] } });
  report('over a panel of four the card offers the four boards, and the rows are for the chosen one (the first)', body(h).includes('id="nrtCopy"') && (body(h).match(/<option value="\d"/g) || []).length === 4 && h.page('NRT.shown.every(e => e.k === 0)'));
  h.page('nrtSetCopy(2)');
  report('choosing board 3 puts the rows on board 3 (k = 2), and the part is the same part', h.page('NRT.shown.every(e => e.k === 2)') && same(rows(h).slice(0, 2), ['R1', 'R2']) && body(h).includes('<option value="2" selected>'));
  h.page('panel.skip = [2]; renderPlacementTable();');
  report('when the board is then left out of the panel the rows move to the first board that is placed, and it is not offered any more', h.page('NRT.shown.every(e => e.k === 0)') && (body(h).match(/<option value="\d"/g) || []).length === 3 && !body(h).includes('<option value="2"'));
  h.page('panel.skip = [0, 1, 2, 3]; renderPlacementTable();');
  report('with every board left out there is no list and the card says so', rows(h).length === 0 && textOf(body(h)).includes('همهٔ بردهای پنل کنار گذاشته شده‌اند'));
  h.page("nrtSetCopy(7); nrtSetCopy('x');");
  report('a board number that does not exist is ignored', h.errors.length === 0);
  note('list', textOf(body(h)));
  h.off();
}

// ============================== 2. ONE click is one part, one preview, one move ==============================
{
  const h = await fresh();
  setJob(h, { components: JOB(), sel: 3 });
  const snap0 = h.page('jobSnapshot()');
  const from = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  const pv = prevReqs(h, from), gv = goReqs(h, from), other = posts(h, from);
  const m = h.page("(() => { const m = boardToMachine(components[0], 0); return [String(m.x), String(m.y)]; })()");
  report('one click on the first row is exactly one preview GET and one go-tip POST (and the status polls of the wait), for nozzle 1 and the machine point of R1 (origin 200, 100 + board 10, 10 = 210, 110)',
    r === true && pv.length === 1 && pv[0].method === 'GET' && gv.length === 1 && gv[0].method === 'POST' && same(other.map(x => x.path), ['/api/nozzle/go-tip'])
    && pv[0].query.nozzle === '1' && pv[0].query.x === m[0] && pv[0].query.y === m[1] && gv[0].query.nozzle === '1' && gv[0].query.x === m[0] && gv[0].query.y === m[1] && m[0] === '210' && m[1] === '110', JSON.stringify([r, pv.map(x => x.search), gv.map(x => x.search), other.map(x => x.path)]));
  report('... the preview came before the move, and a clean target (the reference nozzle, datum current, inside the limits) asked no question', h.requests.indexOf(pv[0]) < h.requests.indexOf(gv[0]) && h.confirms.length === 0);
  const t = rowText(h, 'R1');
  note('R1 after', t);
  report('... the row says it went and the counter stood on the target, and shows the three things side by side and labelled: the page\'s PREDICTION, the SERVER\'s target and the controller\'s READING (X 200, Y 90 = 210 - 10 - 0, 110 - 20)',
    t.includes('رفت؛ شمارندهٔ کنترلر روی هدف ایستاد') && t.includes('خواندن شمارنده: X ۲۰۰، Y ۹۰ mm') && t.includes('هدف سرور: X ۲۰۰، Y ۹۰ mm') && t.includes('پیش‌بینی صفحه: X ۲۰۰، Y ۹۰ mm') && t.includes('حساب صفحه و هدف سرور یکی است'), t);
  report('... the «gantry on board» column already said PREDICTION before the move (reachable, from the calibration) and the column «پیش‌بینی جای گانتری» holds the same X 200, Y 90',
    /data-reach-board="ok"/.test(rowHtml(h, 'R1')) && rowText(h, 'R1').includes('X ۲۰۰، Y ۹۰ mm'));
  report('... and it says that the answer of the eye is not given yet: «با چشم: هنوز دیده نشده», with the three answers to press', t.includes('با چشم: هنوز دیده نشده') && ['نوک روی قطعه بود', 'نوک روی قطعه نبود', 'نتوانستم تشخیص دهم'].every(s => t.includes(s)), t);
  report('... the output line is the route\'s own (the counter reading, «نوک نازل ۱», and that it is only a reading to be looked at), never that the tip arrived', out(h).includes('وضعیت می‌گوید گانتری ایستاده') && out(h).includes('این فقط خواندن شمارنده است') && !/نوک روی قطعه رسید/.test(out(h)), out(h));
  report('... the part selected in the table is the same (index 3), copy 0, the part is not marked verified, and the job\'s snapshot is byte for byte the one from before: nothing was marked changed',
    h.page('selectedIdx') === 3 && h.page('selectedCopy') === 0 && h.page('components[0].verified') === false && h.page('jobSnapshot()') === snap0);
  report('... nothing is pending: no routine left in PAGE_MOTION, TIPGO not busy, the gantry\'s visit flag down, and TIPGO.last holds what that move saw', h.page('pageMotionCodes().length') === 0 && h.page('TIPGO.busy') === false && h.page('FDH.visiting') === false
    && h.page("TIPGO.last && TIPGO.last.nozzle === 1 && TIPGO.last.point.x === 210 && TIPGO.last.target.x === 200 && TIPGO.last.counter.y === 90"));
  const k = h.requests.length;
  await h.advance(60000);
  report('a minute of fake time later nothing more was sent: no second move, no loop, no timer of the card (it has none)', h.requests.slice(k).filter(r => r.path.startsWith('/api/nozzle/')).length === 0 && posts(h, k).length === 0, JSON.stringify(h.requests.slice(k).map(x => x.method + ' ' + x.path)));
  // the list is not walked by itself: only the clicked row has a result
  report('only the clicked row has a result: the other eleven still say «هنوز نرفته»', rows(h).filter(ref => rowText(h, ref).includes('هنوز نرفته')).length === 11);
  h.off();
}

// ============================== 3. «next» is one part per click ==============================
{
  const h = await fresh();
  setJob(h, { components: JOB() });
  const seq = [];
  for (let i = 0; i < 3; i++) {
    const from = h.requests.length;
    const r = await drive(h, 'nrtNext()');
    seq.push([r, goReqs(h, from).length, prevReqs(h, from).length, goReqs(h, from)[0] && goReqs(h, from)[0].query.nozzle]);
  }
  report('three presses of «قطعهٔ بعدی» go to R1, R2, R3 in that order, each exactly one preview and one move (nozzles 1, 2, 3)', same(seq, [[true, 1, 1, '1'], [true, 1, 1, '2'], [true, 1, 1, '3']]), JSON.stringify(seq));
  report('... and the rows R1..R3 say they went, R4 does not', ['R1', 'R2', 'R3'].every(r => rowText(h, r).includes('رفت؛ شمارندهٔ کنترلر')) && rowText(h, 'R4').includes('هنوز نرفته'));
  report('... the summary counts three gone, none looked at, nine not tried', textOf(body(h)).includes('۳ رفته') && textOf(body(h)).includes('۳ هنوز دیده نشده') && textOf(body(h)).includes('۹ هنوز امتحان نشده'), textOf(body(h)).slice(0, 300));
  // the rest, one press each, until all are tried
  for (let i = 0; i < 9; i++) await drive(h, 'nrtNext()');
  const from = h.requests.length;
  const r = await drive(h, 'nrtNext()');
  report('after all twelve were tried a press sends nothing and says so (and how to go again)', r === false && h.requests.slice(from).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('هر قطعهٔ فهرست یک بار امتحان شده است'), out(h));
  report('twelve presses made twelve moves, one per part, in the table\'s order', goReqs(h, h.bootEnd).length === 12 && same(goReqs(h, h.bootEnd).map(x => x.query.nozzle), ['1', '2', '3', '4', '5', '6', '7', '8', '2', '2', '5', '8']), goReqs(h, h.bootEnd).map(x => x.query.nozzle).join(','));
  const g = goReqs(h, h.bootEnd);
  report('... each to the point the page\'s own conversion gives the part (origin 200, 100 + the part\'s board coordinates)', g.every((x, i) => { const c = JOB()[i]; return x.query.x === String(OX + c.x) && x.query.y === String(OY + c.y); }));
  h.page('nrtClear()');
  report('«پاک‌کردن نتیجه‌ها» forgets all of it, in the page only, and sends nothing', rows(h).every(ref => rowText(h, ref).includes('هنوز نرفته')) && out(h).includes('فقط در حافظهٔ همین صفحه') && goReqs(h, h.bootEnd).length === 12);
  h.off();
}

// ============================== 4. the preview alone ==============================
{
  const h = await fresh();
  setJob(h, { components: JOB() });
  const from = h.requests.length;
  await drive(h, 'nrtPreview(2)');
  report('«نمایش نوک (بدون حرکت)» on R3 is one preview GET for nozzle 3 and the point of R3, and no POST at all', prevReqs(h, from).length === 1 && prevReqs(h, from)[0].query.nozzle === '3' && prevReqs(h, from)[0].query.x === '230' && prevReqs(h, from)[0].query.y === '110'
    && h.requests.slice(from).filter(r => r.method === 'POST' && r.path !== '/api/status').length === 0, JSON.stringify(h.requests.slice(from).map(x => x.method + ' ' + x.path)));
  report('... its answer is the preview\'s own (without motion, the gantry target X 175.8, Y 90 for nozzle 3: 230 - 10 - 44.2, 110 - 20, the unmeasured offset warned about, never clearance), and the row is still «هنوز نرفته»',
    out(h).includes('پیش‌نمایش (بدون حرکت)') && out(h).includes('قطعهٔ R3') && out(h).includes('گانتری باید به X ۱۷۵٫۸، Y ۹۰') && out(h).includes('اندازه‌گیری نشده') && rowText(h, 'R3').includes('هنوز نرفته'), out(h));
  note('preview', out(h));
  const before = h.requests.length;
  h.page('nrtPreview(99); nrtPreview(-1); nrtPreview("x"); nrtPreview(1.5);');
  await h.settle();
  report('a row number that is not a row sends nothing and says the row is not what it was', h.requests.slice(before).length === 0 && out(h).includes('این ردیف دیگر همان نیست'), out(h));
  h.off();
}

// ============================== 5. what the existing route refuses it refuses here ==============================
{
  // a part whose target is past a soft limit: the server's preview says so, nothing is sent, and the mark said the same beforehand
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('FAR', -300, 10, 1), P('A2', 20, 10, 2)] });
  report('the board-reach mark of the part past the limit says «⛔ بیرون از حد» in its own row, before anything is pressed', /data-reach-board="no"/.test(rowHtml(h, 'FAR')) && /data-reach-board="ok"/.test(rowHtml(h, 'A1')), rowText(h, 'FAR'));
  const from = h.requests.length;
  const r = await drive(h, 'nrtGo(1)');
  report('pressing it asks the preview, which says the target is outside the soft limits, and sends NO move: the route\'s refusal, with its words and «هیچ فرمان حرکتی فرستاده نشد»',
    r === false && prevReqs(h, from).length === 1 && goReqs(h, from).length === 0 && out(h).includes('بیرون از حدهای نرم') && out(h).includes('هیچ فرمان حرکتی فرستاده نشد'), out(h));
  report('... the row says «نرفت» with the reason, and is not counted as gone', notGone(rowText(h, 'FAR')) && textOf(body(h)).includes('۰ رفته'), rowText(h, 'FAR'));
  report('... «next» then goes to the part after it (it was tried), not back to it', await (async () => { const f2 = h.requests.length; await drive(h, 'nrtNext()'); return goReqs(h, f2).length === 1 && goReqs(h, f2)[0].query.nozzle === '1' && rowText(h, 'A1').includes('رفت؛'); })());
  note('refused', rowText(h, 'FAR'));
  h.off();
}
{
  // a part whose own coordinate is not a number (a job written by another tool: the import refuses such a row, a job file is not checked): boardToMachine would add a null or an empty
  // string as 0 and a numeric string as text, and the gantry would be sent to a point the part is not at. Nothing is asked of the server and nothing is sent, in the card and in the table's button.
  const h = await fresh();
  setJob(h, { components: [P('NUL', null, 10, 1), P('EMP', 10, '', 1), P('STR', '25', 10, 1), P('OKK', 30, 10, 1)] });
  const bad = ['NUL', 'EMP', 'STR'];
  for (let i = 0; i < bad.length; i++) {
    const from = h.requests.length;
    const confirmsBefore = h.confirms.length;
    const r = await drive(h, `nrtGo(${i})`);
    report(`part ${bad[i]} (its x or y is ${i === 0 ? 'null' : i === 1 ? 'an empty string' : 'a numeric string'}): pressing «بردن نوک نازل» asks nothing of the server, asks no question and sends nothing, and says in Persian that the coordinate is not a number`,
      r === false && prevReqs(h, from).length === 0 && goReqs(h, from).length === 0 && posts(h, from).length === 0 && h.confirms.length === confirmsBefore && out(h).includes('مختصات قطعه عدد نیست') && out(h).includes('چیزی فرستاده نشد') && PERSIAN.test(out(h)), out(h));
    report(`... and the row of ${bad[i]} says «نرفت» (not gone), and its board-reach mark says «نامعلوم», not that it reaches`, notGone(rowText(h, bad[i])) && /data-reach-board="unknown"/.test(rowHtml(h, bad[i])) && !rowText(h, bad[i]).includes('می‌رسد'), rowText(h, bad[i]));
    note('bad_coordinate', out(h));
  }
  const fPrev = h.requests.length;
  await drive(h, 'nrtPreview(0)');
  report('«نمایش نوک (بدون حرکت)» of such a part asks nothing either (no preview request for a point that was never worked out)', prevReqs(h, fPrev).length === 0 && goReqs(h, fPrev).length === 0 && out(h).includes('مختصات قطعه عدد نیست'), out(h));
  // the placement tab's own button goes through the same function
  h.page('selectedIdx = 0');
  const fTab = h.requests.length;
  const rTab = await drive(h, 'tipGoComponent()');
  report('the placement tab\'s own «بردن نوک نازل روی این قطعه» refuses the same part the same way (it is the same function), sending nothing', rTab === false && goReqs(h, fTab).length === 0 && prevReqs(h, fTab).length === 0, h.text('tipGoPlaceOut'));
  // the good part next to them still goes: the guard is about the coordinate, not about the list
  const fOk = h.requests.length;
  const rOk = await drive(h, 'nrtGo(3)');
  report('the part with real numbers in the same list still goes (one preview, one move)', rOk === true && prevReqs(h, fOk).length === 1 && goReqs(h, fOk).length === 1, out(h));
  h.off();
}
{
  // the offset of nozzle 3 is the factory's seed: the route asks first. «no» sends nothing, «yes» goes.
  const h = await fresh();
  setJob(h, { components: [P('A3', 30, 10, 3), P('A4', 40, 10, 4)] });
  h.answer.value = false;
  const from = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  report('an unmeasured offset (nozzle 3 is the factory seed) is asked about before anything is sent, naming the nozzle and the part; «no» sends no move and the row says it did not go',
    r === false && h.confirms.length === 1 && h.confirms[0].includes('نازل ۳') && h.confirms[0].includes('قطعهٔ A3') && h.confirms[0].includes('دست روی E-Stop') && goReqs(h, from).length === 0 && notGone(rowText(h, 'A3')), JSON.stringify(h.confirms));
  h.answer.value = true;
  const f2 = h.requests.length;
  await drive(h, 'nrtGo(0)');
  const t = rowText(h, 'A3');
  report('«yes» sends the one move, and the row goes on to say the offset of that nozzle was not measured (in warning colour, never green)', goReqs(h, f2).length === 1 && t.includes('رفت؛') && t.includes('آفست این نازل اندازه‌گیری نشده است') && h.cls('nrtOut').includes('tpv-warn') && !h.cls('nrtOut').includes('tpv-ok'), t);
  report('... the title of the board-reach mark says the offset is the factory seed that nobody measured, i.e. PREDICTED from an unmeasured number', /title="[^"]*آفست کارخانه، اندازه‌گیری نشده/.test(rowHtml(h, 'A3')));
  // a pocket / board origin taught under another datum: also asked
  h.datumCurrent = false;
  h.answer.value = false;
  h.confirms.length = 0;
  const f3 = h.requests.length;
  await drive(h, 'nrtGo(1)');
  report('a target whose datum is not the one in force is asked about too (nozzle 4 here has the unmeasured offset as well: two cautions in one question), and «no» sends nothing', h.confirms.length === 1 && goReqs(h, f3).length === 0 && h.confirms[0].includes('نازل ۴'), JSON.stringify(h.confirms));
  h.off();
}
{
  // the question about the board origin's frame (the job bar's gate) is the same one: asked per move through jobUseGate, answered once
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)], origin: { x: OX, y: OY, frame: { datum_id: 'D9', datum_source: 'corner_manual' } } });
  const gate = h.page("(() => { try { return jobFrameStateNow().state; } catch (e) { return String(e); } })()");
  const from = h.requests.length;
  h.answer.value = false;
  const r = await drive(h, 'nrtGo(0)');
  const asked = h.confirms.length;
  report('an origin taught in another frame (the gantry\'s datum is now Home on the switches, it was taught from a manually set corner) is asked about before the move, by the page\'s own gate for «use the origin»; «no» sends nothing, not even the preview, and the row says the move was not sent',
    gate === 'other' && r === false && asked === 1 && h.confirms[0].includes('بردن نوک نازل روی A1') && goReqs(h, from).length === 0 && prevReqs(h, from).length === 0 && rowText(h, 'A1').includes('نرفت') && out(h).includes('مبدأ برد در قاب دیگری ثبت شده'), JSON.stringify([gate, r, asked, out(h)]));
  h.answer.value = true;
  const f2 = h.requests.length;
  const r2 = await drive(h, 'nrtGo(0)');
  const f3 = h.requests.length;
  const r3 = await drive(h, 'nrtGo(1)');
  report('«yes» goes on (the one move), and the same answer holds for the next part: the question is asked once for this origin in this state (the page\'s rule), not once per part', r2 === true && r3 === true && goReqs(h, f2).length === 2 && goReqs(h, f3).length === 1 && h.confirms.length === 2, JSON.stringify([r2, r3, h.confirms.length]));
  h.off();
}
{
  // no origin, no nozzle, a part that vanished: nothing is asked of the server
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)], origin: null });
  const from = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  report('with no board origin the route says so and sends nothing (no preview either)', r === false && h.requests.slice(from).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('مبدأ برد ثبت نشده'), out(h));
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)] });
  h.page("components[0].nozzle = 4; /* the table was not redrawn yet: the row on the screen is the old one */");
  const f2 = h.requests.length;
  const r2 = await drive(h, 'nrtGo(0)');
  report('a click on a row whose part has been given another nozzle since it was drawn is refused: the row is no longer what it was, nothing is sent, and the list is drawn again',
    r2 === false && h.requests.slice(f2).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('این ردیف دیگر همان نیست') && h.page('NRT.shown[0].nozzle') === 4, out(h));
  h.page("components.splice(0, 1);");
  const f3 = h.requests.length;
  const r3 = await drive(h, 'nrtGo(0)');
  report('... and a click on a row whose part was deleted is refused the same way', r3 === false && h.requests.slice(f3).filter(x => x.path.startsWith('/api/nozzle/')).length === 0);
  h.off();
}
{
  // a refused or lost answer of the route is the route's: shown as such
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)] });
  h.rules.unshift({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { error: 'not_armed', code: 'not_armed' } }) });
  const f = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  report('a refused preview (not armed) sends no move and the row says it did not go, with the route\'s sentence', r === false && goReqs(h, f).length === 0 && notGone(rowText(h, 'A1')) && out(h).includes('هیچ فرمان حرکتی فرستاده نشد'), out(h));
  h.rules.shift();
  h.rules.unshift({ match: r => r.path === '/api/nozzle/go-tip', reply: () => ({ body: { error: 'nozzle_down', code: 'nozzle_down' } }) });
  const f2 = h.requests.length;
  const r2 = await drive(h, 'nrtGo(0)');
  report('a refused move (a nozzle believed down) is shown as the server\'s refusal: one POST was made, the answer was an error, and the row says it did not go and has no eye buttons', r2 === false && goReqs(h, f2).length === 1 && notGone(rowText(h, 'A1')) && !rowHtml(h, 'A1').includes('nrtEye('), rowText(h, 'A1'));
  h.rules.shift();
  h.rules.unshift({ match: r => r.path === '/api/nozzle/go-tip', reply: () => ({ throws: true }) });
  const f3 = h.requests.length;
  h.stat = { x: 0, y: 0, moving: false };
  const r3 = await drive(h, 'nrtGo(0)');
  report('a move whose answer never came (network cut) is NOT «نرفت»: the command left the page, so the row says «فرمان فرستاده شد؛ نتیجه نامعلوم» (never «went», never «did not go») and the page keeps the fact that the POST was issued (TIPGO.sent)',
    r3 === false && goReqs(h, f3).length === 1 && sentUnsure(rowText(h, 'A1')) && !rowHtml(h, 'A1').includes('nrtEye(') && h.page('TIPGO.sent') === true && h.page("Array.from(NRT.steps.values())[0].state") === 'sent_unconfirmed', rowText(h, 'A1'));
  note('sent_unconfirmed', rowText(h, 'A1'));
  // «next» does not go on past a move whose effect is unknown: nothing is sent, the refusal names the part and says what clears it
  h.rules.shift();
  const f4 = h.requests.length;
  const rN = await drive(h, 'nrtNext()');
  report('«قطعهٔ بعدی» after it is refused while that row stands: false, nothing at all is sent (no preview, no move), and the sentence names the part (A1), says the gantry may be travelling and what lifts it (look at the status, press the row again or clear the results)',
    rN === false && h.requests.slice(f4).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('«قطعهٔ بعدی» شروع نشد') && out(h).includes('قطعهٔ A1') && out(h).includes('معلوم نیست گانتری ایستاده است') && out(h).includes('پاک‌کردن نتیجه‌ها') && out(h).includes('چیزی فرستاده نشد') && textOf(body(h)).includes('۱ فرمان فرستاده شد و نتیجه‌اش نامعلوم است'), out(h));
  note('next_refused_unsure', out(h));
  // the row can be pressed again by hand (an explicit act); when the counter then stands on the target the unknown is replaced by the result
  h.stat = { x: 0, y: 0, moving: false };
  const rAgain = await drive(h, 'nrtGo(0)');
  report('pressing the same row again (the operator\'s own act) goes through the route, and when the counter then stands on the target the row says it went and «next» is free again', rAgain === true && rowText(h, 'A1').includes('رفت؛') && !sentUnsure(rowText(h, 'A1')) && h.page('Array.from(NRT.steps.values()).every(x => x.state === \'went\')'));
  h.off();
}

// ============================== 6. in flight, beside a 0201 plan, and STOP ==============================
{
  const h = await fresh();
  setJob(h, { components: JOB() });
  h.hold = true;
  const p = Promise.resolve(h.page('nrtGo(0)'));
  await h.advance(300);
  const during = clone(h.page('({ codes: pageMotionCodes(), visiting: FDH.visiting, busy: TIPGO.busy, cur: NRT.cur })'));
  report('while the move is in flight the routine is registered as nrtGo, the gantry\'s pending flag is up and the row says it is going', same(during.codes, ['nrtGo']) && during.visiting === true && during.busy === true && /^0\|\d+$/.test(during.cur) && rowHtml(h, 'R1').includes('class="selected"') && !rowHtml(h, 'R2').includes('class="selected"') && rowText(h, 'R1').includes('در حال رفتن'), JSON.stringify(during));
  const f = h.requests.length;
  const r2 = await h.page('nrtGo(1)');
  report('a second click during it is refused with the route\'s «still pending» sentence and sends nothing (no preview, no move)', r2 === false && h.requests.slice(f).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('هنوز تمام نشده است'), out(h));
  const f2 = h.requests.length;
  report('... and the refused click leaves the row it was for untouched: no result is recorded for R2 and it still says «هنوز نرفته» (the refusal belongs to the move in flight, not to R2)', h.page('NRT.steps.size') === 0 && rowText(h, 'R2').includes('هنوز نرفته'), rowText(h, 'R2'));
  const r3 = await h.page('nrtNext()');
  report('«next» during it is refused the same way (the first row not tried is R2, and it is not sent)', r3 === false && h.requests.slice(f2).filter(x => x.path.startsWith('/api/nozzle/')).length === 0);
  h.release();
  let finished = false;
  p.then(() => { finished = true; });
  for (let t = 0; !finished && t < 20000; t += 100) await h.advance(100);
  report('released, the move ends, the row says it went, and the registration and the pending flag are gone', finished && rowText(h, 'R1').includes('رفت؛') && h.page('pageMotionCodes().length') === 0 && h.page('FDH.visiting') === false && h.page('TIPGO.busy') === false);
  h.hold = false;
  h.page('VCAL.busy = true');
  const f3 = h.requests.length;
  const toasts0 = h.page('typeof __toast');
  const r4 = await drive(h, 'nrtGo(1)');
  report('while a 0201 plan runs (VCAL.busy) the click is refused by pageMotion: false and nothing sent', r4 === false && h.requests.slice(f3).filter(x => x.path.startsWith('/api/')).length === 0, JSON.stringify(h.requests.slice(f3).map(x => x.path)) + toasts0);
  h.page('VCAL.busy = false');
  h.off();
}
{
  // STOP while waiting for the counter
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)] });
  const orig = h.rules.findIndex(r => r.match({ path: '/api/nozzle/go-tip', method: 'POST' }));
  h.rules.unshift({ match: r => r.path === '/api/nozzle/go-tip', reply: () => { h.stat = { x: 0, y: 0, moving: true }; return { body: clone(GO_OK) }; } });
  let finished = false;
  const p = Promise.resolve(h.page('nrtGo(0)')).then(v => { finished = true; return v; });
  await h.advance(600);
  h.page('stopCount++');
  for (let t = 0; !finished && t < 3000; t += 100) await h.advance(100);
  const r = await p;
  report('a STOP pressed while the move waits for the counter ends the wait with the STOP named, claims no arrival, does not mark the part as gone and does NOT say nothing was sent (the POST was issued before the STOP: the row says its effect is unknown)', finished && r === false && out(h).includes('STOP یا Disarm زده شد') && !out(h).includes('وضعیت می‌گوید گانتری ایستاده') && !rowText(h, 'A1').includes('رفت؛') && sentUnsure(rowText(h, 'A1')) && h.page('TIPGO.sent') === true, rowText(h, 'A1'));
  void orig;
  h.off();
}

// ============================== 7. predicted, read, looked at ==============================
{
  const h = await fresh();
  setJob(h, { components: JOB() });
  await drive(h, 'nrtGo(1)');
  await drive(h, 'nrtGo(2)');
  const from = h.requests.length;
  const snap = h.page('jobSnapshot()');
  const calBefore = JSON.stringify(h.cal);
  const ok1 = h.page("nrtEye(1, 'on')");
  report('the operator\'s «نوک روی قطعه بود» is recorded for R2: it shows «با چشم (نظر شما)», the summary counts one on the part, and nothing at all is sent', ok1 === true && rowText(h, 'R2').includes('با چشم (نظر شما): نوک روی قطعه بود') && textOf(body(h)).includes('با چشم (نظر شما): ۱ روی قطعه، ۰ نه، ۰ نامطمئن، ۱ هنوز دیده نشده') && h.requests.slice(from).length === 0, textOf(body(h)).slice(0, 300));
  report('... the same answer again takes it back; another answer replaces it', (h.page("nrtEye(1, 'on')"), rowText(h, 'R2').includes('با چشم: هنوز دیده نشده')) && (h.page("nrtEye(1, 'unsure')"), rowText(h, 'R2').includes('نتوانستم تشخیص دهم')));
  h.page("nrtEye(2, 'off')");
  report('«نوک روی قطعه نبود» for R3 is shown in the bad colour, counted, and brings the hint about the calibration (one nozzle: its offset; all of them: the board origin, marks or top_link) that says the card corrects and stores nothing',
    /class="tpv-bad">با چشم \(نظر شما\): نوک روی قطعه نبود/.test(rowHtml(h, 'R3')) && textOf(body(h)).includes('۱ نه') && textOf(body(h)).includes('آفست همان نازل را در کالیبراسیون بررسی کنید') && textOf(body(h)).includes('این کارت چیزی را اصلاح یا ذخیره نمی‌کند'), textOf(body(h)).slice(0, 500));
  report('the answer is for a row that went: a row nothing was tried for refuses it (and says so), and an answer that is not one of the three is refused', h.page("nrtEye(5, 'on')") === false && out(h).includes('«با چشم» فقط برای ردیفی ثبت می‌شود') && h.page("nrtEye(1, 'banana')") === false && h.page("nrtEye(1, '__proto__')") === false);
  report('nothing was written by any of it: still no request, the job\'s snapshot is the same bytes, the calibration the server holds is the same bytes, no component is marked verified, and the selection is the same',
    h.requests.slice(from).length === 0 && h.page('jobSnapshot()') === snap && JSON.stringify(h.cal) === calBefore && h.page('components.every(c => c.verified === false)') && h.page('selectedIdx') === -1);
  report('the card says, in the text it shows, that «با چشم» is the operator\'s opinion kept in the page only and that the prediction is not a measurement',
    textOf(body(h)).includes('«با چشم» نظر خود شماست: فقط در حافظهٔ همین صفحه می‌ماند، ذخیره نمی‌شود، اندازه‌گیری حساب نمی‌شود') && textOf(body(h)).includes('پیش‌بینی همان حساب صفحه و سرور است'));
  note('eye', textOf(body(h)));
  // an answer goes stale when the part's place or nozzle changes after it
  h.page(`boardOrigin = { x: ${OX + 1}, y: ${OY} }; renderPlacementTable();`);
  report('when the board origin changes after the move, the result is «قدیمی», counted as not gone, its eye buttons are gone, and an answer for it is refused',
    rowText(h, 'R2').includes('قدیمی') && !rowHtml(h, 'R2').includes('nrtEye(') && h.page("nrtEye(1, 'on')") === false && textOf(body(h)).includes('۰ رفته'), rowText(h, 'R2'));
  const f2 = h.requests.length;
  await drive(h, 'nrtNext()');
  report('... and «next» goes to the first row not tried: the stale rows count as not tried, so it is R1 now, one move', goReqs(h, f2).length === 1 && goReqs(h, f2)[0].query.nozzle === '1' && goReqs(h, f2)[0].query.x === String(OX + 1 + 10));
  // the nozzle changed
  h.page(`boardOrigin = { x: ${OX}, y: ${OY} }; renderPlacementTable();`);
  await drive(h, 'nrtGo(3)');
  h.page("components[3].nozzle = 6; renderPlacementTable();");
  report('when the nozzle of the part is changed after the move the result is «قدیمی» (and the row shows the new nozzle)', rowText(h, 'R4').includes('قدیمی') && h.page('NRT.shown[3].nozzle') === 6);
  // another job
  await drive(h, 'nrtGo(0)');
  const had = h.page('NRT.steps.size');
  h.page('components = ' + JSON.stringify(JOB()) + '; renderPlacementTable();');
  report('loading another job (a new list of parts) forgets every result and answer of the old one', had >= 1 && h.page('NRT.steps.size') === 0 && rows(h).every(ref => rowText(h, ref).includes('هنوز نرفته')));
  h.off();
}

// ============================== 8. the page's prediction beside the server's target ==============================
{
  const h = await fresh();
  setJob(h, { components: [P('S1', 11.1234, 17.9876, 2), P('S2', 20, 10, 2)] });
  h.skew = { x: 0.5, y: 0 };
  await drive(h, 'nrtGo(0)');
  const t = rowText(h, 'S1');
  report('a server whose target differs from the page\'s prediction by 0.5 mm is NOTICED: the row says «⚠ حساب صفحه با هدف سرور ۰٫۵ mm فرق دارد» and does not say the two are the same', t.includes('⚠ حساب صفحه با هدف سرور ۰٫۵ mm فرق دارد') && !t.includes('یکی است'), t);
  h.skew = { x: 0, y: 0 };
  await drive(h, 'nrtGo(1)');
  report('with the server doing the same arithmetic the row says the two are the same', rowText(h, 'S2').includes('حساب صفحه و هدف سرور یکی است'));
  // sub-micron: a point exactly between two microns (the server rounds half to even, the page rounds the point first): within the tolerance, said to be the same
  setJob(h, { components: [P('T1', 10.0005, 10.0005, 2)] });
  await drive(h, 'nrtGo(0)');
  const d = h.page("(() => { const g = reachBoardGeometry(components[0], 0); const s = TIPGO.last.target; return [g.gx, g.gy, s.x, s.y]; })()");
  report('a point exactly between two microns: the page and the server may differ by one micron, and the row still says the two are the same (the tolerance is 1.5 microns, nothing looser)', Math.abs(d[0] - d[2]) <= 0.001 + 1e-9 && Math.abs(d[1] - d[3]) <= 0.001 + 1e-9 && rowText(h, 'T1').includes('یکی است'), JSON.stringify(d));
  report('... the tolerance in the page is 0.0015 mm', h.page('NRT_AGREE_MM') === 0.0015);
  // a wide check: 40 parts over all nozzles, the page's own prediction equals the server's target to the micron
  const rnd = (() => { let s = 4242; return () => { s = (s * 1103515245 + 12345) & 0x7fffffff; return s / 0x7fffffff; }; })();
  const parts = Array.from({ length: 40 }, (_, i) => P(`W${i + 1}`, Math.round((rnd() * 400 - 20) * 1000) / 1000, Math.round((rnd() * 300) * 1000) / 1000, (i % 8) + 1));
  setJob(h, { components: parts, origin: { x: 160, y: 90 }, flipX: false });
  const bad = [];
  for (let i = 0; i < 40; i++) {
    const c = parts[i];
    const m = h.page(`(() => { const m = boardToMachine(components[${i}], 0); return [m.x, m.y]; })()`);
    const s = serverTarget(c.nozzle, m[0], m[1]);
    const g = h.page(`(() => { const g = reachBoardGeometry(components[${i}], 0); return [g.gx, g.gy, g.state]; })()`);
    if (Math.abs(g[0] - s.gx) > 0.0011 || Math.abs(g[1] - s.gy) > 0.0011 || (g[2] === 'no') !== s.out) bad.push(`${c.ref}: page ${g} server ${s.gx},${s.gy},${s.out}`);
  }
  report('on 40 parts of all eight nozzles over and past the travel, the page\'s predicted gantry place equals the server\'s target (within one micron of rounding) and the page and the server agree on which are outside the limits', bad.length === 0, bad.slice(0, 3).join(' | '));
  h.off();
}

// ============================== 8b. edges the mutation check found untested ==============================
{
  // (a) a row is for the part OBJECT it was drawn for: another object in its place (same name, same numbers) with no redraw in between is not that row any more
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)] });
  h.page('components[0] = Object.assign({}, components[0])');
  const f = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  report('a part object replaced behind the card\'s back (same reference, same numbers, no redraw) is not the row that was drawn: the click sends nothing and says the row is no longer the same one',
    r === false && h.requests.slice(f).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('این ردیف دیگر همان نیست'), out(h));
  note('replaced', out(h));
  // (b) the board of a row left out of the panel without a redraw
  setJob(h, { components: [P('A1', 10, 10, 1)], panel: { cols: 2, rows: 1, pitch_x: 100, pitch_y: 0, skip: [] } });
  h.page('nrtSetCopy(1)');
  report('the card is on board 2 of a panel of two (the row is for k = 1)', h.page('NRT.shown.length === 1 && NRT.shown[0].k === 1'));
  h.page('panel.skip = [1]');   // board 2 left out; nothing redraws
  const f2 = h.requests.length;
  const r2 = await drive(h, 'nrtGo(0)');
  report('a board left out of the panel after the rows were drawn: the click on its row sends nothing and says the row is no longer the same one',
    r2 === false && h.requests.slice(f2).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('این ردیف دیگر همان نیست'), out(h));
  h.off();
}
{
  // (c) a result is stale when ANY of the point's two numbers moved: the board origin's Y alone
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)] });
  await drive(h, 'nrtGo(0)');
  report('after a move the row says it went (not stale)', rowText(h, 'A1').includes('رفت؛') && !rowText(h, 'A1').includes('قدیمی'));
  h.page(`boardOrigin = { x: ${OX}, y: ${OY + 1} }; renderPlacementTable();`);
  report('when only the Y of the board origin changes after the move the result is «قدیمی» (a stale result is judged on both numbers of the point)', rowText(h, 'A1').includes('قدیمی') && !rowHtml(h, 'A1').includes('nrtEye(') && textOf(body(h)).includes('۰ رفته'), rowText(h, 'A1'));
  // (d) «next» after it: the stale row is the first not tried, not the second row
  const f = h.requests.length;
  await drive(h, 'nrtNext()');
  report('«next» then goes to the stale row again (it is the first one not validly tried: nozzle 1), not on to the second', goReqs(h, f).length === 1 && goReqs(h, f)[0].query.nozzle === '1' && goReqs(h, f)[0].query.y === String(OY + 1 + 10), JSON.stringify(goReqs(h, f).map(r => r.query)));
  h.off();
}
{
  // (e) «one part for each nozzle» is nozzle by nozzle whatever order the table has
  const h = await fresh();
  setJob(h, { components: [P('B8', 10, 10, 8), P('B3', 20, 10, 3), P('B5', 30, 10, 5), P('B3b', 40, 10, 3)] });
  h.page("nrtSetScope('one_per_nozzle')");
  report('scope «یک قطعه برای هر نازلِ استفاده‌شده» lists the first part of each nozzle in NOZZLE order (3, 5, 8), however the table is ordered, and not the second part of nozzle 3', same(rows(h), ['B3', 'B5', 'B8']), JSON.stringify(rows(h)));
  // (f) the cap on rows
  const many = Array.from({ length: 260 }, (_, i) => P('M' + (i + 1), 10 + (i % 50), 10, (i % 8) + 1));
  h.page("nrtSetScope('all')");
  setJob(h, { components: many });
  report('a list of 260 parts draws 200 rows and says so (the card never draws an unbounded table), and counts all 260 in the list', h.page('NRT.shown.length') === 200 && h.page('NRT_MAX_ROWS') === 200 && textOf(body(h)).includes('۲۶۰ قطعه در فهرست') && textOf(body(h)).includes('فقط ۲۰۰ ردیف اول نشان داده می‌شود') && (body(h).match(/onclick="nrtGo\(/g) || []).length === 200, textOf(body(h)).slice(0, 200));
  h.off();
}
{
  // (g) the route's own «unsure» is carried to the row: the answer to the move was unreadable, the counter stands on the target anyway
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)] });
  h.rules.unshift({ match: r => r.path === '/api/nozzle/go-tip' && r.method === 'POST', reply: r => {
    const t = serverTarget(Number(r.query.nozzle), Number(r.query.x), Number(r.query.y));
    h.stat = { x: t.gx, y: t.gy, moving: false };
    return { body: {} };
  } });
  const f = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  const t = rowText(h, 'A1');
  report('when the answer to the move is unreadable but the counter stands on the target, the row says it went AND that it is not known whether the command was sent (never a clean result)',
    r === true && goReqs(h, f).length === 1 && t.includes('رفت؛') && t.includes('جواب سرور به فرمان حرکت خوانده نشد؛ معلوم نیست فرمان فرستاده شد') && h.page('TIPGO.last.unsure') === true && h.page('TIPGO.last.clean') === false, t);
  note('unsure', t);
  h.off();
}
{
  // (h) TIPGO.last holds only what the LAST move saw: a move that is refused after a good one leaves it null
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('FAR', -300, 10, 1)] });
  await drive(h, 'nrtGo(0)');
  report('after a good move TIPGO.last holds what it saw (the nozzle, the point it sent, the server\'s target and the counter)', (() => { const l = clone(h.page('TIPGO.last')); return !!l && l.nozzle === 1 && l.point && l.point.x === OX + 10 && l.point.y === OY + 10 && !!l.target && !!l.counter; })());
  await drive(h, 'nrtGo(1)');
  report('... and a move refused after it (a target past a soft limit) leaves TIPGO.last null: the next reader cannot take the old move for the new one', h.page('TIPGO.last') === null && notGone(rowText(h, 'FAR')));
  h.off();
}
{
  // (i) the table's own button sends the SELECTED board's point (the card shares its function)
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)], panel: { cols: 2, rows: 1, pitch_x: 100, pitch_y: 0, skip: [] }, sel: 0 });
  h.page('selectedCopy = 1');
  const e1 = clone(h.page('(() => { const m = boardToMachine(components[0], 1); return [m.x, m.y]; })()'));
  const e0 = clone(h.page('(() => { const m = boardToMachine(components[0], 0); return [m.x, m.y]; })()'));
  const f = h.requests.length;
  const r = await drive(h, 'tipGoComponent()');
  report('the placement tab\'s own «بردن نوک نازل روی این قطعه» with board 2 selected sends board 2\'s point (not board 1\'s): the preview and the move name x = ' + e1[0],
    r === true && e1[0] !== e0[0] && goReqs(h, f).length === 1 && goReqs(h, f)[0].query.x === String(e1[0]) && prevReqs(h, f)[0].query.x === String(e1[0]), JSON.stringify(goReqs(h, f).map(q => q.query)) + JSON.stringify([e0, e1]));
  h.off();
}
{
  // (j) what the card shows as READ is the controller's counter, not the target: the counter stands 4 microns off the target (inside the 10 micron the route accepts)
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)] });
  h.counterOff = { x: 0.004, y: -0.003 };
  await drive(h, 'nrtGo(0)');
  const l = clone(h.page('TIPGO.last'));
  const t = rowText(h, 'A1');
  const fa = v => h.page(`reachFaNum(${v})`);
  report('the counter the card shows (خواندن شمارنده) is the controller\'s reading, 4 microns off the target, and the target is shown next to it as the server\'s own number',
    !!l && Math.abs(l.counter.x - l.target.x - 0.004) < 1e-9 && Math.abs(l.counter.y - l.target.y + 0.003) < 1e-9
    && t.includes(`خواندن شمارنده: X ${fa(l.counter.x)}، Y ${fa(l.counter.y)} mm`) && t.includes(`هدف سرور: X ${fa(l.target.x)}، Y ${fa(l.target.y)} mm`) && fa(l.counter.x) !== fa(l.target.x), t);
  h.off();
}
{
  // (k) the card's mark is for the board its row is on: board 1 reaches, board 2 does not (the table's column judges the part over the whole panel)
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)], panel: { cols: 2, rows: 1, pitch_x: 700, pitch_y: 0, skip: [] } });
  report('for a part that reaches on board 1 and is far outside the soft limits on board 2, the PANEL verdict is «no» (the table\'s column), as set up', h.page('reachPartVerdict(components[0]).state') === 'no');
  report('... while the card\'s row on board 1 says it reaches (the row is one board: only that board is judged)', /data-reach-board="ok"/.test(rowHtml(h, 'A1')), rowHtml(h, 'A1').slice(0, 200));
  h.page('nrtSetCopy(1)');
  report('... and on board 2 the card\'s row says it is outside the soft limits', /data-reach-board="no"/.test(rowHtml(h, 'A1')) && /بیرون از حد X بالا/.test(rowText(h, 'A1')), rowText(h, 'A1').slice(0, 200));
  h.off();
}

{
  // everything the card draws that came from outside is escaped: a part's name (from a CAD file) and a sentence the server answered with
  const h = await fresh();
  const evil = '<img src=x onerror=alert(1)>';
  setJob(h, { components: [P(evil, 10, 10, 1), P('A2', 20, 10, 2)] });
  const b0 = body(h);
  report('a part named «<img src=x onerror=alert(1)>» is drawn as text in the card\'s row (no raw tag in the card), and the row can still be pressed', !b0.includes('<img') && b0.includes('&lt;img src=x onerror=alert(1)&gt;') && b0.includes('onclick="nrtGo(0)"'), b0.slice(0, 300));
  h.rules.unshift({ match: r => r.path === '/api/nozzle/tip-preview', reply: () => ({ body: { error: '<i onclick=boom()>refused</i>', code: 'zz_unknown_code' } }) });
  await drive(h, 'nrtGo(1)');
  const b1 = body(h);
  report('a refusal sentence from the server that carries markup is drawn as text in the row and in its title (no raw tag, no raw attribute break), and the row says it did not go',
    !b1.includes('<i onclick') && !/title="[^"]*"[^>]*onclick=boom/.test(b1) && notGone(rowText(h, 'A2')), b1.slice(b1.indexOf('A2'), b1.indexOf('A2') + 400));
  report('... and in the card\'s answer line (textContent: markup stays text)', !h.markup('nrtOut').includes('<i onclick'), h.markup('nrtOut'));
  h.off();
}

// ============================== 8c. S4 fix round (2026-11-11): what the review found ==============================
{
  // (a) the move's POST was SENT and the gantry was never seen to stop (the answer says success, the status stays «moving»): not «نرفت», and «next» does not send a second move
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)] });
  h.rules.unshift({ match: r => r.path === '/api/nozzle/go-tip' && r.method === 'POST', reply: () => { h.stat = { x: 100, y: 100, moving: true }; return { body: clone(GO_OK) }; } });
  const f = h.requests.length;
  const r = await drive(h, 'nrtGo(0)', 60000);
  report('the answer to the move is a success but the status keeps saying the gantry moves (the wait runs out): the row says «فرمان فرستاده شد؛ نتیجه نامعلوم» and that the gantry was last seen moving, never «نرفت»',
    r === false && goReqs(h, f).length === 1 && sentUnsure(rowText(h, 'A1')) && rowText(h, 'A1').includes('در حرکت') && h.page("Array.from(NRT.steps.values())[0].state") === 'sent_unconfirmed', rowText(h, 'A1'));
  const f2 = h.requests.length;
  await drive(h, 'nrtNext()');
  report('... and «next» sends NOTHING: no second go-tip while the first may still be travelling (the review\'s probe sent x=220 here)', goReqs(h, f2).length === 0 && prevReqs(h, f2).length === 0 && out(h).includes('«قطعهٔ بعدی» شروع نشد'), out(h));
  h.page('nrtClear()');
  report('«پاک‌کردن نتیجه‌ها» lifts the stop (the operator has looked): the next press goes on to the first row and sends one move', (h.rules.shift(), true) && await (async () => { const f3 = h.requests.length; await drive(h, 'nrtNext()'); return goReqs(h, f3).length === 1 && goReqs(h, f3)[0].query.nozzle === '1'; })());
  h.off();
}
{
  // (b) a move refused BEFORE the POST, or refused by the server's answer, was never sent: «نرفت (هیچ فرمانی فرستاده نشد)», TIPGO.sent is false, and «next» goes on
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2), P('A3', 30, 10, 1)] });
  h.rules.unshift({ match: r => r.path === '/api/nozzle/go-tip', reply: () => ({ body: { error: 'nozzle_down', code: 'nozzle_down' } }) });
  await drive(h, 'nrtGo(0)');
  report('a move the server REFUSED (one POST, an error answer) says «نرفت (هیچ فرمانی فرستاده نشد)», TIPGO.sent is false again, and it is not an unknown', notGone(rowText(h, 'A1')) && h.page('TIPGO.sent') === false && h.page("Array.from(NRT.steps.values())[0].state") === 'not_sent' && !textOf(body(h)).includes('نتیجه‌اش نامعلوم'), rowText(h, 'A1'));
  h.rules.shift();   // the server accepts again
  const f = h.requests.length;
  await drive(h, 'nrtNext()');
  report('... and «next» goes on to the row after it (a refusal is not an unknown): one move, for nozzle 2', goReqs(h, f).length === 1 && goReqs(h, f)[0].query.nozzle === '2' && rowText(h, 'A2').includes('رفت؛'));
  h.off();
}
{
  // (c) a refused part FIRST in the list: «next» skips it (it was tried) and goes to the next one; it never sends the refused part again
  const h = await fresh();
  setJob(h, { components: [P('FAR', -300, 10, 1), P('A1', 10, 10, 1), P('A2', 20, 10, 2)] });
  const f1 = h.requests.length;
  const r1 = await drive(h, 'nrtNext()');
  report('«next» on a list that starts with a part past the soft limit: the preview is asked for FAR and refuses, no move is sent, and FAR says «نرفت (هیچ فرمانی فرستاده نشد)»', r1 === false && prevReqs(h, f1).length === 1 && goReqs(h, f1).length === 0 && notGone(rowText(h, 'FAR')), out(h));
  const f2 = h.requests.length;
  const r2 = await drive(h, 'nrtNext()');
  report('the second «next» does not go back to FAR: it moves for A1 (nozzle 1, x = 210)', r2 === true && goReqs(h, f2).length === 1 && goReqs(h, f2)[0].query.x === '210' && prevReqs(h, f2).length === 1 && prevReqs(h, f2)[0].query.x === '210', JSON.stringify(h.requests.slice(f2).map(x => x.path + x.search)));
  const f3 = h.requests.length;
  await drive(h, 'nrtNext()');
  report('the third goes to A2 (nozzle 2), and the fourth has nothing left and sends nothing', goReqs(h, f3).length === 1 && goReqs(h, f3)[0].query.nozzle === '2' && await (async () => { const f4 = h.requests.length; const r4 = await drive(h, 'nrtNext()'); return r4 === false && h.requests.slice(f4).filter(x => x.path.startsWith('/api/nozzle/')).length === 0; })());
  h.off();
}
{
  // (d) two rows with ONE name (the import warns and lets both in; the run plan refuses it later): each row keeps its own result, and «next» walks them all
  const h = await fresh();
  setJob(h, { components: [P('U1', 10, 10, 1), P('U1', 50, 60, 1), P('U2', 70, 10, 1)] });
  const seq = [];
  for (let i = 0; i < 3; i++) { const f = h.requests.length; await drive(h, 'nrtNext()'); const g = goReqs(h, f); seq.push(g.length === 1 ? g[0].query.x + ',' + g[0].query.y : 'none'); }
  report('three presses of «next» over U1 (10, 10), U1 (50, 60) and U2 (70, 10) go to the three different points in order (the review\'s probe alternated between the first two and never reached U2)', same(seq, ['210,110', '250,160', '270,110']), JSON.stringify(seq));
  report('... every one of the three rows says it went, none says «قدیمی», and a fourth press has nothing left', (body(h).match(/رفت؛ شمارندهٔ کنترلر روی هدف ایستاد/g) || []).length === 3 && !rows(h).some(ref => rowText(h, ref).includes('قدیمی')) && h.page('NRT.steps.size') === 3 && await (async () => { const f = h.requests.length; const r = await drive(h, 'nrtNext()'); return r === false && goReqs(h, f).length === 0; })());
  // the answer of the eye belongs to its own row
  h.page("nrtEye(0, 'on')");
  report('the eye\'s answer on the first U1 is on that row only (not on the other U1)', rowText(h, 'U1').includes('نوک روی قطعه بود') && textOf(body(h)).split('U1').length === 3 && (body(h).match(/با چشم \(نظر شما\): نوک روی قطعه بود/g) || []).length === 1);
  h.off();
}
{
  // (e) a board that is NOT the first: the card's move sends THAT board's point (a mutant that sends board 1's point instead survived)
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)], panel: { cols: 2, rows: 1, pitch_x: 50, pitch_y: 0, skip: [] } });
  h.page('nrtSetCopy(1)');
  const f = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  const g = goReqs(h, f), pv = prevReqs(h, f);
  report('on a panel of two boards 50 mm apart the card\'s move for board 2 sends x = 260 (origin 200 + the part 10 + the pitch 50) and y = 110, and the preview before it asks the same point; board 1 would have been 210',
    r === true && g.length === 1 && g[0].query.x === '260' && g[0].query.y === '110' && pv.length === 1 && pv[0].query.x === '260' && h.page('TIPGO.last.point.x') === 260, JSON.stringify([g.map(x => x.query), pv.map(x => x.query)]));
  report('... the row says it is board 2\'s (the result carries the point that was sent: 260), and the same part on board 1 is a different row with no result', h.page('NRT.shown[0].k') === 1 && h.page("Array.from(NRT.steps.values())[0].point.x") === 260 && (h.page('nrtSetCopy(0)'), rowText(h, 'A1').includes('هنوز نرفته')));
  h.off();
}
{
  // (f) a row whose part was left out or put on the bottom layer AFTER the list was drawn (no redraw): the click sends nothing and the list is drawn again
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2), P('A3', 30, 10, 3)] });
  h.page('components[0].skip = true');
  const f = h.requests.length;
  const r = await drive(h, 'nrtGo(0)');
  report('a part ticked «not placed» after the card was drawn (no redraw): its row\'s button sends nothing (no preview, no move) and says the row is no longer what it was',
    r === false && h.requests.slice(f).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('این ردیف دیگر همان نیست') && !h.page('NRT.shown.some(e => e.ref === \'A1\')'), out(h));
  h.page('components[1].side = \'bottom\'');
  const f2 = h.requests.length;
  const r2 = await drive(h, 'nrtGo(0)');
  report('a part moved to the bottom layer after the card was drawn: the same refusal, nothing sent', r2 === false && h.requests.slice(f2).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('این ردیف دیگر همان نیست'), out(h));
  h.page('components[2].skip = true');   // the list was drawn again by the refusals: row 0 is A3 now, and it is left out behind the card's back
  const f3 = h.requests.length;
  h.page('nrtPreview(0)');
  await h.settle();
  report('... and the preview button of such a stale row asks nothing either (and says the row is no longer what it was)', h.requests.slice(f3).filter(x => x.path.startsWith('/api/nozzle/')).length === 0 && out(h).includes('این ردیف دیگر همان نیست'), out(h));
  h.off();
}
{
  // (g) the page's prediction against the server's target is compared on BOTH axes, with the tolerance between 1.4 and 1.6 microns on each
  const h = await fresh();
  const cases = [['x', 0.01, false], ['y', 0.01, false], ['x', 0.0014, true], ['y', 0.0014, true], ['x', 0.0016, false], ['y', 0.0016, false], ['x', -0.01, false], ['y', -0.01, false]];
  const got = [];
  for (const [axis, d, agree] of cases) {
    setJob(h, { components: [P('S1', 11.1234, 17.9876, 2)] });
    h.skew = { x: axis === 'x' ? d : 0, y: axis === 'y' ? d : 0 };
    await drive(h, 'nrtGo(0)');
    const t = rowText(h, 'S1');
    const said = t.includes('حساب صفحه و هدف سرور یکی است') ? true : (t.includes('حساب صفحه با هدف سرور') && t.includes('فرق دارد') ? false : null);
    got.push([axis, d, said === agree]);
  }
  report('a skew of 10 microns on X alone, on Y alone, and of 1.6 microns on either axis (either sign) is reported as a difference; 1.4 microns on either axis is within the tolerance (the compare reads both axes, and the tolerance is 1.5 microns)',
    got.every(x => x[2]), JSON.stringify(got.filter(x => !x[2])));
  report('... and the difference is named in millimetres on its own axis (a 10 micron Y skew says ۰٫۰۱ mm)', (() => { h.skew = { x: 0, y: 0.01 }; return true; })() && await (async () => { setJob(h, { components: [P('S1', 11.1234, 17.9876, 2)] }); await drive(h, 'nrtGo(0)'); return rowText(h, 'S1').includes('⚠ حساب صفحه با هدف سرور ۰٫۰۱ mm فرق دارد'); })());
  h.off();
}
{
  // (h) the tooltip of a reachable mark names X and Y in that order, and the page's prediction column holds X first (x != y)
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)] });
  const title = (/data-reach-board="ok" title="([^"]*)"/.exec(rowHtml(h, 'A1')) || [])[1] || '';
  report('the mark\'s tooltip says where the gantry must stand as «X ۲۰۰، Y ۹۰» (200 != 90, so a swap of the two shows), that it is a prediction from top_link and the nozzle\'s offset, and that it is no permission to move', title.includes('باید روی X ۲۰۰، Y ۹۰ برود') && title.includes('پیش‌بینی') && title.includes('مجوز حرکت نیست'), title);
  h.off();
}
{
  // (i) a nozzle of 0 or of -1 on the part: refused on the page, in Persian, with no request (the card's list never offers such a part, the table's button can be pressed on it)
  const h = await fresh();
  setJob(h, { components: [P('N0', 10, 10, 0), P('NM', 20, 10, -1), P('N1', 30, 10, 1)] });
  const res = [];
  for (const i of [0, 1]) {
    h.page(`selectedIdx = ${i}`);
    const f = h.requests.length;
    const r = await drive(h, 'tipGoComponent()');
    res.push([r, goReqs(h, f).length, prevReqs(h, f).length, h.text('tipGoPlaceOut').includes('به این قطعه نازلی داده نشده است') && h.text('tipGoPlaceOut').includes('چیزی فرستاده نشد'), h.confirms.length]);
  }
  report('the placement tab\'s «بردن نوک نازل روی این قطعه» on a part with nozzle 0, and on one with nozzle -1, sends nothing (no preview, no move, no question) and says no nozzle is given', res.every(x => x[0] === false && x[1] === 0 && x[2] === 0 && x[3] === true && x[4] === 0), JSON.stringify(res));
  report('... and the card\'s list does not offer them at all (only N1 is a row)', same(rows(h), ['N1']), JSON.stringify(rows(h)));
  h.off();
}
{
  // (j) the board origin's FRAME: the mark and the card say when the origin was taught in another frame or in none; nothing is refused for it
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1)], origin: { x: OX, y: OY, frame: { datum_id: 'D1', datum_source: 'switch_home' } } });
  const same1 = h.page('jobFrameStateNow().state');
  report('an origin taught in the frame in force (the status says datum D1 from the switch home) draws no frame note on the card and none in the mark\'s tooltip', same1 === 'same' && !body(h).includes('id="nrtFrame"') && !/title="[^"]*قابی غیر از قاب فعلی/.test(rowHtml(h, 'A1')), same1);
  setJob(h, { components: [P('A1', 10, 10, 1)], origin: { x: OX, y: OY, frame: { datum_id: 'D9', datum_source: 'corner_manual' } } });
  const other = h.page('jobFrameStateNow().state');
  report('an origin taught in ANOTHER frame: the card shows a visible warning line and the mark\'s tooltip carries it, saying the mark does not check the frame and blocks nothing; the mark still reads «می‌رسد (پیش‌بینی)» (it is a prediction, and the move asks its own question)',
    other === 'other' && textOf(body(h)).includes('مبدأ برد در قابی غیر از قاب فعلی گانتری گرفته شده است') && body(h).includes('id="nrtFrame"') && /title="[^"]*مبدأ برد در قابی غیر از قاب فعلی گانتری گرفته شده است؛ این علامت قاب مبدأ را بررسی نمی‌کند و چیزی را مسدود نمی‌کند/.test(rowHtml(h, 'A1')) && rowText(h, 'A1').includes('می‌رسد (پیش‌بینی)'), other);
  setJob(h, { components: [P('A1', 10, 10, 1)], origin: { x: OX, y: OY } });
  report('an origin with no frame at all (a job from before the frame was recorded) says so too: «قاب مبدأ برد نامعلوم است»', h.page('jobFrameStateNow().state') === 'unknown' && textOf(body(h)).includes('قاب مبدأ برد نامعلوم است') && /title="[^"]*قاب مبدأ برد نامعلوم است/.test(rowHtml(h, 'A1')));
  note('frame_note', textOf(body(h)));
  h.off();
}
{
  // (k) the same non-number-coordinate class in the other consumers of boardToMachine: the run plan, the camera visit, the single-part preview and the AOI tour. Each refuses, and sends nothing
  const h = await fresh();
  const bad = [P('NUL', null, 10, 1), P('EMP', 10, '', 2), P('STR', '25', 10, 3)];
  setJob(h, { components: bad.concat([P('OKK', 30, 10, 1)]) });
  const plan = clone(h.page("buildRunPlan({ mode: 'air' })"));
  report('buildRunPlan refuses a job with a part whose x or y is null, an empty string or a numeric string: no plan is built, and the problem names the three parts (it used to build one that placed NUL at the board\'s origin)',
    plan.ok === false && plan.plan === null && plan.problems.some(t => t.includes('3 '.replace('3', '۳')) && t.includes('مختصاتش عدد نیست') && t.includes('NUL') && t.includes('EMP') && t.includes('STR') && !t.includes('OKK')), JSON.stringify(plan.problems));
  note('plan_problem', plan.problems.join('\n'));
  setJob(h, { components: [P('NUL', null, 10, 1, { skip: true }), P('BOT', 10, '', 2, { side: 'bottom' }), P('OKK', 30, 10, 1)] });
  const plan2 = clone(h.page("buildRunPlan({ mode: 'air' })"));
  report('... a part left out or on the bottom layer is not placed, so its coordinate is not judged (the refusal is for the parts the plan would carry)', !plan2.problems.some(t => t.includes('مختصاتش عدد نیست')), JSON.stringify(plan2.problems));
  setJob(h, { components: bad.concat([P('OKK', 30, 10, 1)]) });
  const f = h.requests.length;
  h.page('selectedIdx = 0');
  const camRes = [];
  for (let i = 0; i < 3; i++) camRes.push(await drive(h, `moveCameraToComponent(components[${i}], 0)`));
  report('moveCameraToComponent (the camera visit: «۱) بردن دوربین بالا روی قطعه», which moves the gantry) refuses the three parts: null, no /api/moveto request, no question, and a toast in Persian that the coordinate is not a number',
    camRes.every(v => v === null) && h.requests.slice(f).filter(x => x.path === '/api/moveto').length === 0 && h.confirms.length === 0 && h.text('refusalToast').includes('مختصات قطعه عدد نیست') && h.text('refusalToast').includes('دوربین حرکت داده نشد'), JSON.stringify([camRes, h.requests.slice(f).map(x => x.path), h.text('refusalToast')]));
  const gotoRes = [];
  for (let i = 0; i < 3; i++) { h.page(`selectedIdx = ${i}`); gotoRes.push(await drive(h, 'gotoSelected()')); }
  report('... and the button\'s own function (gotoSelected) sends no /api/moveto for any of them either', h.requests.slice(f).filter(x => x.path === '/api/moveto').length === 0, JSON.stringify(gotoRes));
  const f2 = h.requests.length;
  const prevOut = [];
  for (let i = 0; i < 3; i++) { h.page(`selectedIdx = ${i}`); await drive(h, 'tpvPreviewComponent()'); prevOut.push(h.text('tpvPlaceOut')); }
  report('the single-part preview (tpvPreviewComponent, «نمایش نوک روی این قطعه») asks no preview of the server for any of them and says the coordinate is not a number', prevReqs(h, f2).length === 0 && prevOut.every(t => t.includes('مختصات قطعه عدد نیست') && t.includes('چیزی فرستاده نشد')), JSON.stringify(prevOut));
  const aoi = clone(h.page('aoiPrepare({ pkg: new Map() })'));
  report('the AOI tour (aoiPrepare) refuses the job: the three parts are listed as having no readable place and no tour is built', aoi.ok === false && aoi.problems.some(t => t.includes('قابل خواندن ندارد') && t.includes('NUL') && t.includes('EMP') && t.includes('STR')) && aoi.parts.length === 0, JSON.stringify(aoi.problems));
  setJob(h, { components: [P('OKK', 30, 10, 1), P('OK2', 40, 10, 2)] });
  const aoiOk = clone(h.page('aoiPrepare({ pkg: new Map() })'));
  const planOk = clone(h.page("buildRunPlan({ mode: 'air' })"));
  report('control: the same calls on a job of real numbers raise none of those refusals (the guard is about the coordinate, not about the job)', !aoiOk.problems.some(t => t.includes('قابل خواندن ندارد')) && !planOk.problems.some(t => t.includes('مختصاتش عدد نیست')), JSON.stringify([aoiOk.problems, planOk.problems]));
  h.off();
}

{
  // (l) the PAGE fails inside a move (a bug, not the machine): nothing is swallowed, and the row says what is known: nothing was sent, or it was sent and not seen to arrive
  const h = await fresh();
  setJob(h, { components: [P('A1', 10, 10, 1), P('A2', 20, 10, 2)] });
  h.page("globalThis.__tgr = tipGoPartRun; tipGoPartRun = async () => { throw new Error('boom-before-send'); }");
  // like drive, but the rejection is caught at once (an unhandled one is what the page-error check below counts)
  const driveErr = async (expr) => { let fin = false, err = ''; const p = Promise.resolve(h.page(expr)).then(() => { fin = true; }, e => { fin = true; err = String(e && e.message || e); }); for (let t = 0; !fin && t < 45000; t += 100) await h.advance(100); await p; return err; };
  let thrown = await driveErr('nrtGo(0)');
  report('an exception inside the page before anything is sent is NOT swallowed (the click rejects with it), and the row says «نرفت (هیچ فرمانی فرستاده نشد)» with the unexpected-error sentence, so it is never mistaken for a result',
    thrown.includes('boom-before-send') && notGone(rowText(h, 'A1')) && rowText(h, 'A1').includes('خطای غیرمنتظره در صفحه پیش از فرستادن فرمان') && h.page("Array.from(NRT.steps.values())[0].state") === 'not_sent', thrown + ' | ' + rowText(h, 'A1'));
  h.page("tipGoPartRun = async () => { TIPGO.sent = true; throw new Error('boom-after-send'); }");
  thrown = await driveErr('nrtGo(1)');
  report('an exception after the move was sent (TIPGO.sent true) is rethrown too, and its row is an UNKNOWN (sent, arrival not seen), never «نرفت»; «next» then sends nothing',
    thrown.includes('boom-after-send') && sentUnsure(rowText(h, 'A2')) && !notGone(rowText(h, 'A2')) && h.page("Array.from(NRT.steps.values()).map(x => x.state).join()") === 'not_sent,sent_unconfirmed', thrown + ' | ' + rowText(h, 'A2'));
  h.page('tipGoPartRun = globalThis.__tgr');
  const f = h.requests.length;
  await drive(h, 'nrtNext()');
  report('... with the real route back, «next» still refuses while that unknown stands: no preview and no move are sent', goReqs(h, f).length === 0 && prevReqs(h, f).length === 0 && out(h).includes('«قطعهٔ بعدی» شروع نشد'), out(h));
  h.off();
}
// ============================== 9. the whole run: what could have moved anything ==============================
{
  const reqs = allPages.flatMap(h => h.requests.slice(h.bootEnd));
  const writes = reqs.filter(r => r.method !== 'GET' && r.origin === 'localhost:8080' && r.path !== '/api/status' && r.path !== '/api/production/stats');
  report('across ' + allPages.length + ' pages and ' + reqs.length + ' requests the only request that could move or write anything was POST /api/nozzle/go-tip (' + writes.length + ' of them); not one write of the job, a feeder, the calibration, the cycle file or a nozzle\'s Z, valve or vacuum',
    writes.length > 0 && writes.every(r => r.path === '/api/nozzle/go-tip' && r.method === 'POST'), uniq(writes.map(r => r.method + ' ' + r.path)).join(', '));
  const bootPosts = allPages.flatMap(h => h.requests.slice(0, h.bootEnd)).filter(r => r.method === 'POST' && r.path !== '/api/status' && r.path !== '/api/production/stats');
  report('the pages\' own start-up wrote nothing either (the only POSTs at boot are the two background reads, the status and the production counters)', bootPosts.length === 0, uniq(bootPosts.map(r => r.path)).join(','));
  report('every read in the run was a GET of the preview, the status, the calibration, the taught pockets or the page\'s own lists; and no request named a machine address: loopback names only',
    reqs.filter(r => r.method === 'GET').every(r => ['/api/nozzle/tip-preview', '/api/status', '/api/run/status', '/api/calibration/get', '/api/cycle/data', '/api/jobs/list', '/api/health', '/api/v2/cal/active'].includes(r.path) || r.origin !== 'localhost:8080')
    && allPages.every(h => h.requests.every(r => !/192\.168\./.test(r.origin))), uniq(reqs.filter(r => r.method === 'GET').map(r => r.path)).join(','));
  report('the page raised no uncaught error in the run, never reloaded itself, and nothing asked a question the test did not expect', allPages.every(h => h.errors.length === 0), allPages.flatMap(h => h.errors).map(e => String(e && e.message)).slice(0, 3).join(' | '));
  note('card', allPages.map(h => { try { return textOf(h.markup('nrtBody')); } catch (e) { return ''; } }).join('\n'));
  allPages.forEach(h => { note('out', h.text('nrtOut')); });
}

// ============================== 10. every sentence the card showed ==============================
{
  const texts = shownTexts.map(x => x[1]);
  const bad = texts.filter(t => BAD_WORDS.test(t.replace(/top_link|NaN-free/g, '')));
  report(`every sentence the card showed in this test (${texts.length}) is free of undefined, NaN, null and [object]`, texts.length >= 8 && bad.length === 0, bad.slice(0, 2).join(' | ').slice(0, 200));
  const latinOnly = texts.filter(t => !PERSIAN.test(t));
  report('... and every one of them is Persian (it has Persian letters)', latinOnly.length === 0, latinOnly.slice(0, 3).join(' | '));
  const claims = texts.filter(t => /تأیید شد|تأیید شده|آموزش داده شد|اندازه‌گیری شد|ثبت شد|ذخیره شد|مجاز است|ایمن است|رسید/.test(t));
  report('... and none of them says something was taught, verified, measured, recorded, saved, allowed, safe or that the tip arrived', claims.length === 0, claims.slice(0, 2).join(' | ').slice(0, 300));
}
if (process.env.NRT_SHOW) for (const [tag, t] of shownTexts) console.log(`--- ${tag}\n${t}`);   // to read what the operator reads: NRT_SHOW=1 node scripts/test_nozzle_route_page.mjs
for (const h of allPages) h.off();
done();
